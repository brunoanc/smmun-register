\set ON_ERROR_STOP on
-- Ejecutar con psql en un directorio privado. La segunda pasada requiere -v apply=1.
begin isolation level repeatable read;
-- El prefijo visible evita fórmulas y se compara sin quitar apóstrofos del nombre original.
create temp table pending_names on commit drop as
select *, 'Nombre · ' || full_name as csv_name from (
    select c.display_id as source_id, 0::bigint as member, c.roster_name as full_name
    from delegation.official_codes c
    where c.edition=:'edition' and not c.revoked and c.submission is null and c.first_name is null
    union all
    select r.id, m.position, m.name
    from faculty.requests r join faculty.groups g on g.id=r.group_id and g.edition=r.edition
    cross join lateral unnest(r.roster) with ordinality m(name,position)
    where r.edition=:'edition' and g.cancelled_at is null and r.payment_status='in_review' and r.roster_members is null
) names;

\if :{?apply}
select :'apply' = '1' as import_names \gset
\else
\set import_names false
\endif

\if :import_names
create temp table reviewed_names (
    source_id uuid, member bigint, full_name text not null,
    first_name text, last_name text,
    review text not null check (review in ('verified','corrected','deferred')),
    primary key(source_id,member),
    check (case when review='deferred' then
        coalesce(first_name,'')='' and coalesce(last_name,'')=''
    else
        first_name is not null and first_name ~ '\S' and first_name=btrim(first_name) and
        last_name is not null and last_name ~ '\S' and last_name=btrim(last_name)
    end)
) on commit drop;
\copy reviewed_names from 'registration-names.csv' csv header
do $$
begin
    if exists(select from pending_names p full join reviewed_names n using(source_id,member)
        where p.source_id is null or n.source_id is null or p.csv_name is distinct from n.full_name) then
        raise exception 'La lista cambió o está incompleta. Vuelve a exportar y revisar los nombres.';
    end if;
    if exists(select from pending_names p join reviewed_names n using(source_id,member)
        where n.review='verified' and regexp_replace(n.first_name||' '||n.last_name, '\s+', ' ', 'g') <>
            regexp_replace(btrim(p.full_name), '\s+', ' ', 'g')) then
        raise exception 'El nombre verificado no coincide con el original. Revisa la separación o confirma la corrección.';
    end if;
end $$;

update delegation.official_codes c set first_name=n.first_name, last_name=n.last_name,
    roster_name=case when n.review='corrected' then n.first_name||' '||n.last_name else c.roster_name end
from reviewed_names n where n.member=0 and n.review<>'deferred' and c.display_id=n.source_id and c.first_name is null;

-- Un pago solo puede emitir códigos cuando se verificó la lista completa.
update faculty.requests r set roster_members=names.members, roster=names.roster
from (
    select source_id, jsonb_agg(jsonb_build_object('firstName',first_name,'lastName',last_name) order by member) members,
        array_agg(case when n.review='corrected' then first_name||' '||last_name else p.full_name end order by member) roster
    from reviewed_names n join pending_names p using(source_id,member)
    where member>0 group by source_id having bool_and(n.review<>'deferred')
) names where r.id=names.source_id and r.roster_members is null;
\else
\copy (select source_id,member,csv_name as full_name,null as first_name,null as last_name,null as review from pending_names order by source_id,member) to 'registration-names.csv' csv header force quote *
\endif
commit;
