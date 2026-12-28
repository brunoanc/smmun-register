-- Enrollment is local to each project. Panel account management cannot grant this permission.
create table delegation.cleanup_operators (
    slot smallint primary key check (slot in (1,2)),
    operator_id uuid unique not null references auth.users(id) on delete cascade
);
alter table delegation.cleanup_operators enable row level security;
revoke all on delegation.cleanup_operators from public, anon, authenticated, service_role;

create function public.registration_cleanup_preview() returns jsonb
language sql stable security definer set search_path='' as $$
    select jsonb_build_object('edition',delegation.panel_edition(),
        'registrations',(select count(*) from delegation.submissions),
        'groups',(select count(*) from faculty.groups),
        'payments',(select count(*) from faculty.requests),
        'lastRegistration',(select max(internal_number)::text from delegation.submissions),
        'lastPayment',(select max(received_at) from faculty.requests),
        'lastCleanup',(select max(id)::text from delegation.panel_audit where operation='registration_cleanup'))
    from delegation.cleanup_operators
    where operator_id=auth.uid() and delegation.staff_role(auth.uid()) in ('technology','secretary_general')
$$;

create function public.clear_registrations(confirmation text, expected jsonb) returns void
language plpgsql security definer set search_path='' as $$
declare
    actor_id uuid := auth.uid();
    target text;
begin
    if delegation.staff_role(actor_id) is null or not exists (
        select from delegation.cleanup_operators where operator_id=actor_id for update
    ) or delegation.staff_role(actor_id) not in ('technology','secretary_general') then
        raise insufficient_privilege;
    end if;
    lock table delegation.editions, faculty.editions, delegation.submission_attempts,
        delegation.submissions, faculty.groups, faculty.requests, delegation.official_codes,
        delegation.placements, delegation.assignment_runs, delegation.receipt_outbox,
        faculty.receipt_outbox, mail.jobs, delegation.panel_audit, delegation.rate_limits
        in share row exclusive mode nowait;
    target := delegation.panel_edition();
    if confirmation is distinct from 'BORRAR ' || target
        or expected is null or expected is distinct from public.registration_cleanup_preview()
        or exists(select from delegation.editions where is_open)
        or (select count(*) from faculty.editions) <> 1
        or not exists(select from faculty.editions where edition=target and not is_open)
        or exists(select from delegation.submission_attempts where rejection is null)
        or exists(select from mail.jobs where state='sending') then
        raise exception 'cleanup_blocked';
    end if;

    delete from delegation.panel_audit a where
        exists(select from delegation.submissions s where a.subject in (s.folio::text,s.internal_number::text))
        or exists(select from faculty.groups g where a.subject in (g.folio::text,g.id::text))
        or exists(select from faculty.requests r where a.subject=r.id::text);
    delete from mail.jobs where edition=target;
    delete from delegation.receipt_outbox;
    delete from faculty.receipt_outbox;
    delete from delegation.placements;
    delete from delegation.official_codes;
    delete from delegation.assignment_runs;
    delete from delegation.submission_attempts;
    delete from delegation.submissions where edition=target;
    delete from faculty.requests where edition=target;
    delete from faculty.groups where edition=target;
    delete from delegation.rate_limits;
    insert into delegation.panel_audit(actor,operation,subject)
        values(actor_id,'registration_cleanup',target);
end $$;
revoke all on function public.registration_cleanup_preview(), public.clear_registrations(text,jsonb)
    from public, anon, authenticated, service_role;
grant execute on function public.registration_cleanup_preview(), public.clear_registrations(text,jsonb)
    to authenticated;

-- Only live manual faculty entries need an acknowledgment. Public entries already enqueue one.
create function mail.manual_faculty_receipt() returns trigger
language plpgsql security definer set search_path='' as $$
begin
    if exists(select from mail.settings where edition=new.edition and mode='live') then
        insert into faculty.receipt_outbox(request_id) values(new.id);
    end if;
    return new;
end $$;
revoke all on function mail.manual_faculty_receipt() from public, anon, authenticated, service_role;
create trigger manual_faculty_receipt after insert on faculty.requests
    for each row when (new.manual_actor is not null) execute function mail.manual_faculty_receipt();
