-- Keep the UUID in the audit log. Resolve only the actors in the authorized page.
do $migration$
declare
    snapshot text := pg_get_functiondef('public.staging_panel_snapshot(text)'::regprocedure);
    source text := 'select * from delegation.panel_audit order by id desc limit 100';
begin
    if array_length(string_to_array(snapshot,source),1) is distinct from 2 then
        raise exception 'Unexpected audit snapshot definition';
    end if;
    execute replace(snapshot,source,$sql$
        select event.id, event.at, event.operation, event.subject, event.detail,
            coalesce(nullif(account.email,''), 'Cuenta no disponible · ' || left(event.actor::text,8)) as actor
        from (select * from delegation.panel_audit order by id desc limit 100) event
        left join auth.users account on account.id=event.actor and account.deleted_at is null
    $sql$);
end $migration$;
