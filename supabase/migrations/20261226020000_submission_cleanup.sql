create or replace function delegation.orphaned_receipts()
returns table(path text) language plpgsql security definer set search_path='' as $$
begin
    delete from delegation.submission_attempts where rejection is not null and expires_at<=statement_timestamp();
    update delegation.submission_attempts set rejection='{"error":"submission_rejected"}',
        expires_at=clock_timestamp()+interval '48 hours'
    where rejection is null and expires_at<=statement_timestamp();
    return query select o.name from storage.objects o
    where o.bucket_id='delegation-receipts' and o.created_at < now()-interval '1 hour'
      and not exists (select from delegation.submissions s where s.receipt_path=o.name)
      and not exists (select from faculty.requests r where r.receipt_path=o.name)
      and not exists (select from delegation.submission_attempts a where a.receipt_path=o.name and a.rejection is null)
    order by o.created_at limit 50;
end
$$;
