-- La visibilidad de un rol agotado no aporta plazas al cálculo de cupo.
do $migration$
declare
    snapshot_sql text := pg_get_functiondef('delegation.snapshot(text,integer)'::regprocedure);
    submit_sql text := pg_get_functiondef('delegation.submit(text,uuid,text,text,jsonb,text[])'::regprocedure);
    visibility constant text := 'r.disponible and p.confirmed < r.assignment_capacity';
    preference_limit constant text := $sql$(snapshot#>>'{requirements,maxDelegationPreferences}')::integer$sql$;
begin
    if strpos(snapshot_sql,visibility)=0 or strpos(submit_sql,preference_limit)=0 then
        raise exception 'Cambió el contrato de preferencias de delegaciones';
    end if;
    execute replace(snapshot_sql,visibility,
        $sql$((r.disponible and p.confirmed < r.assignment_capacity)
             or (people_count=1 and r.committee='Corte IDH' and p.confirmed >= r.assignment_capacity))$sql$);
    execute replace(submit_sql,preference_limit,
        $sql$case when choice->>'committee'='Corte IDH' then 1 else $sql$ || preference_limit || ' end');
end $migration$;

create index rate_limits_window_start on delegation.rate_limits(window_start);

-- El worker invoca esta función también en modo cleanup y sin correos pendientes.
create or replace function delegation.orphaned_receipts()
returns table(path text) language plpgsql security definer set search_path='' as $$
begin
    delete from delegation.rate_limits where window_start < statement_timestamp() - interval '1 hour';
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
