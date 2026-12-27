alter table delegation.registration_settings
    drop constraint registration_settings_max_receipt_bytes_check,
    add constraint registration_settings_max_receipt_bytes_check check (max_receipt_bytes between 16 and 10000000);

alter table faculty.editions
    drop constraint faculty_privacy_url,
    add constraint faculty_privacy_url check (
        privacy_url ~* '^(/($|[^/\\[:space:]][^\\[:space:]]*)|https?://[^/?#\\[:space:]]+[^\\[:space:]]*)$'),
    drop constraint faculty_open_settings,
    add constraint faculty_open_settings check (not is_open or
        (unit_amount is not null and coalesce(instructions,'') ~ '\S' and privacy_url is not null));

-- La recepción manual omite solo el cierre general de la edición.
create function delegation.modality_status(target text, people_count integer, official boolean)
returns jsonb language plpgsql stable set search_path='' as $$
declare
    mode text;
    details jsonb;
    paid boolean;
begin
    select m.state into mode from delegation.modality_limits m
    where m.edition=target and m.people=people_count and m.official=modality_status.official;
    if mode in ('closed','upcoming') then return jsonb_build_object('open',false,'state',mode); end if;

    details := delegation.snapshot(target,people_count);
    mode := coalesce(mode,case when (details->>'hasCapacity')::boolean then 'open' else 'waitlist' end);
    paid := not official and mode='open';
    return (details-'hasCapacity') || jsonb_build_object('open',true,'state',mode,'paymentRequired',paid,
        'amount',case when paid then details->'amount' end);
end $$;
revoke all on function delegation.modality_status(text,integer,boolean) from public,anon,authenticated,service_role;

create or replace function delegation.status(target text, people_count integer default null, official boolean default false)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
    settings delegation.editions;
    mode text;
begin
    select * into settings from delegation.editions where edition=target;
    if settings.is_open is not true then
        return jsonb_build_object('open',false,'state',case when settings.upcoming then 'upcoming' else 'closed' end);
    end if;
    if people_count is not null then return delegation.modality_status(target,people_count,official); end if;

    -- Una plaza para dos también admite a una persona. Las reservas cuentan para ambos límites.
    with occupancy as (
        select lower(r.committee) committee, sum(p.people) people
        from delegation.placements p join catalog.representations r on r.id=p.representation
        where r.edition=target group by lower(r.committee)
    ), capacity as (
        select max(least(45-coalesce(o.people,0),case when r.allows_co_delegation then 2 else 1 end)) as people
        from catalog.representations r
        left join occupancy o on o.committee=lower(r.committee)
        where r.edition=target and r.disponible and r.assignment_capacity >
            (select count(*) from delegation.placements p where p.representation=r.id)
    ), modes as materialized (
        -- Reutilizar el estado calculado al ordenar las cuatro modalidades.
        select coalesce(m.state,case when n <= (select people from capacity) then 'open' else 'waitlist' end) as state
        from generate_series(1,2) n cross join (values(true),(false)) t(b)
        left join delegation.modality_limits m on m.edition=target and m.people=n and m.official=b
    )
    select state into mode from modes order by array_position(array['open','waitlist','upcoming','closed'],state) limit 1;
    if mode in ('closed','upcoming') then return jsonb_build_object('open',false,'state',mode); end if;
    return jsonb_build_object('open',true,'state',mode,'edition',delegation.settings(target)->>'edition');
end $$;

create or replace function delegation.code_details(target text, code_digest text) returns jsonb
language sql stable security definer set search_path='' as $$
    select jsonb_build_object('firstName',c.first_name,'lastName',c.last_name,
        'delegationName',nullif(btrim(g.contact->>'institution'),''))
    from delegation.official_codes c join delegation.editions e using(edition)
    left join faculty.groups g on g.edition=c.edition and g.id=c.official_delegation
    where e.edition=target and e.is_open and c.digest=code_digest and c.submission is null
        and not c.revoked and c.first_name is not null and g.cancelled_at is null
        and exists (
            select from generate_series(1,2) n
            where not exists (select from delegation.modality_limits m
                where m.edition=target and m.official and m.people=n and m.state in ('closed','upcoming'))
        )
$$;

drop function delegation.staging_manual_status(uuid,integer);
create function delegation.staging_manual_status(operator_id uuid, people integer, official boolean default false)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
    if not delegation.active_staging_operator(operator_id) then raise insufficient_privilege; end if;
    return delegation.modality_status(delegation.panel_edition(),people,official);
end $$;
revoke all on function delegation.staging_manual_status(uuid,integer,boolean) from public,anon,authenticated,service_role;
grant execute on function delegation.staging_manual_status(uuid,integer,boolean) to delegation_intake;

-- Los reenvíos nuevos ya cuentan solo los códigos con nombres verificados.
alter table mail.jobs add column legacy_resend boolean not null default false;
update mail.jobs set legacy_resend=true where kind='resend' and state in ('pending','sending');

-- La copia, el conteo de reenvíos y la entrega consultan la misma vista.
create or replace view mail.available with (security_invoker=true) as
select c.* from delegation.official_codes c join faculty.requests r
on r.id=c.faculty_request_id and r.edition=c.edition and r.group_id=c.official_delegation
where r.payment_status='approved' and not c.revoked and c.submission is null and c.first_name is not null;

-- Las aprobaciones esperan los nombres del pago y los reenvíos anteriores los de todo el grupo.
create function mail.awaiting_names(j mail.jobs) returns boolean
language sql stable set search_path='' as $$
    select (j.kind='approval' or (j.kind='resend' and j.legacy_resend)) and exists (
        select from faculty.requests r join faculty.groups g on g.id=r.group_id
        join delegation.official_codes c on c.faculty_request_id=r.id and c.official_delegation=g.id
        where (j.kind='resend' or r.id=j.payment) and r.payment_status='approved' and g.id=j.group_id
            and g.edition=j.edition and r.edition=j.edition and c.edition=j.edition
            and g.cancelled_at is null and g.contact->>'email'=j.recipient
            and not c.revoked and c.submission is null and c.first_name is null
    )
$$;
revoke all on function mail.awaiting_names(mail.jobs) from public,anon,authenticated,service_role;

create or replace function mail.hold(group_key uuid) returns text language sql stable set search_path='' as $$
    select case
        when bool_or(mail.awaiting_names(j)) filter (where state in ('pending','sending')) then 'names'
        when bool_or(state in ('pending','sending')) then 'pending'
        when bool_or(state in ('accepted','delivered') and updated_at>now()-interval '1 minute') then 'recent'
    end from mail.jobs j where group_id=group_key and kind in ('approval','resend')
$$;

do $migration$
declare
    claim text := pg_get_functiondef('mail.claim(text,text)'::regprocedure);
    overview text := pg_get_functiondef('mail.overview(uuid,boolean)'::regprocedure);
    finance text := pg_get_functiondef('delegation.finance_codes(uuid)'::regprocedure);
begin
    claim := replace(claim, 'and q.next_attempt<=now()', 'and q.next_attempt<=now() and not mail.awaiting_names(q)');
    overview := replace(overview, $sql$'recoverable',c.sealed_code is not null$sql$,
        $sql$'recoverable',c.first_name is not null and c.sealed_code is not null$sql$);
    overview := replace(overview, $sql$else 'Disponible' end$sql$,
        $sql$when c.first_name is null then 'Nombre pendiente' else 'Disponible' end$sql$);
    finance := replace(finance, $sql$else 'Disponible' end$sql$,
        $sql$when item.first_name is null then 'Nombre pendiente' else 'Disponible' end$sql$);
    finance := replace(finance, 'original := extensions.pgp_sym_decrypt(item.sealed_code, item.decrypted_secret);',
        'original := case when item.first_name is not null then extensions.pgp_sym_decrypt(item.sealed_code, item.decrypted_secret) end;');
    finance := replace(finance, 'if item.sealed_code is not null and',
        'if item.first_name is not null and item.sealed_code is not null and');
    if claim not like '%not mail.awaiting_names(q)%'
        or overview not like '%Nombre pendiente%' or overview not like '%c.first_name is not null and c.sealed_code%'
        or finance not like '%Nombre pendiente%' or finance not like '%original := case when item.first_name%'
        or finance not like '%if item.first_name is not null and item.sealed_code%' then
        raise exception 'Cambió el contrato de consulta de códigos';
    end if;
    execute claim;
    execute overview;
    execute finance;
end $migration$;

-- Una plaza libre no levanta una restricción explícita de lista de espera.
create function delegation.batch_held(s delegation.submissions) returns boolean
language sql stable set search_path='' as $$
    select s.waitlisted and exists (
        select from delegation.modality_limits m where m.edition=s.edition and m.state='waitlist'
            and m.people=jsonb_array_length(s.payload->'participants')
            and m.official=exists(select from delegation.official_codes c where c.submission=s.internal_number)
    )
$$;
revoke all on function delegation.batch_held(delegation.submissions) from public,anon,authenticated,service_role;

do $migration$
declare
    panel text := pg_get_functiondef('public.staging_panel_snapshot(text)'::regprocedure);
    pending text := pg_get_functiondef('public.staging_panel_assignment_status()'::regprocedure);
    registration text := pg_get_functiondef('faculty.register(text,uuid,text,text,jsonb,uuid)'::regprocedure);
begin
    panel := replace(panel, $sql$'faculty', to_jsonb(f)$sql$,
        $sql$'faculty', to_jsonb(f) || jsonb_build_object('clabe',delegation.settings(target)->'clabe',
            'requirements',delegation.settings(target)->'requirements',
            'paymentRevision',delegation.payment_revision(delegation.settings(target),f.instructions))$sql$);
    -- El estado público omite la revisión de pago cuando la recepción está cerrada.
    registration := replace(registration, 'current_status := faculty.status(target);',
        $sql$current_status := case when manual then jsonb_build_object('paymentRevision',
            delegation.payment_revision(delegation.settings(target),settings.instructions))
            else faculty.status(target) end;$sql$);
    panel := replace(panel, $sql$'checked', s.assignment_checked_at is not null$sql$,
        $sql$'checked', s.assignment_checked_at is not null, 'batchHeld', delegation.batch_held(s)$sql$);
    pending := replace(pending, 'and s.assignment_checked_at is null',
        'and s.assignment_checked_at is null and not delegation.batch_held(s)');
    if panel not like '%delegation.payment_revision(%' or panel not like '%delegation.batch_held(s)%'
        or registration not like '%delegation.payment_revision(%'
        or pending not like '%delegation.batch_held(s)%' then
        raise exception 'Cambió el contrato de consultas del panel';
    end if;
    execute panel;
    execute pending;
    execute registration;
end $migration$;

create or replace function delegation.run_staging_batch(manual boolean, operator_id uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
    target constant text := delegation.panel_edition();
    submission_row record;
    examined bigint[];
    candidate_state jsonb := '[{"placements":[],"used":{},"counts":{},"people":{},"preference":0,"balance":0}]';
    winner jsonb;
    capacity jsonb;
    occupied jsonb;
    seated jsonb;
    saved integer;
    committee_weight integer;
    rank_count integer;
begin
    perform 1 from delegation.editions where edition=target for update;
    if not found then return jsonb_build_object('examined',0,'placed',0); end if;
    perform pg_advisory_xact_lock(hashtextextended('catalog.representations:' || target, 0));
    select array_agg(internal_number order by received_at, internal_number) into examined
    from delegation.submissions s where edition=target and payment_status='approved'
        and cancelled_at is null and jsonb_array_length(payload->'preferences')>0
        and (manual or assignment_checked_at is null) and not delegation.batch_held(s)
        and not exists (select from delegation.placements where submission=s.internal_number);
    if coalesce(cardinality(examined),0) < (case when manual then 1 else 10 end) then
        return jsonb_build_object('examined',0,'placed',0);
    end if;

    -- Las preferencias guardadas pueden superar los límites actuales de la edición.
    select greatest(10,max(jsonb_array_length(choice->'ids'))),
        greatest(3,max(jsonb_array_length(s.payload->'preferences')))
    into committee_weight,rank_count
    from delegation.submissions s cross join lateral jsonb_array_elements(s.payload->'preferences') choice
    where s.internal_number=any(examined);

    select jsonb_object_agg(committee, size), jsonb_object_agg(committee, placements), jsonb_object_agg(committee, people)
    into capacity, occupied, seated
    from (
        select lower(r.committee) committee, sum(r.assignment_capacity) size, sum(p.placements) placements, coalesce(sum(p.people),0) people
        from catalog.representations r cross join lateral (select count(*) placements, sum(people) people
            from delegation.placements where representation=r.id) p
        where r.edition=target and (r.disponible or p.placements>0)
        group by lower(r.committee)
    ) counts;

    -- Conservar los mejores estados parciales. El ancho acota el tiempo del ensayo.
    for submission_row in
        select internal_number, payload, jsonb_array_length(payload->'participants') people
        from delegation.submissions where internal_number=any(examined)
        order by received_at, internal_number
    loop
        with options as (
            select r.id, lower(r.committee) committee,
                -c.priority*committee_weight-i.priority preference,
                r.assignment_capacity - p.placements as remaining
            from jsonb_array_elements(submission_row.payload->'preferences') with ordinality c(choice, priority)
            cross join lateral jsonb_array_elements_text(c.choice->'ids') with ordinality i(id, priority)
            join catalog.representations r on r.id=i.id::uuid and r.edition=target and r.disponible
            cross join lateral (select count(*) placements from delegation.placements where representation=r.id) p
            where lower(r.committee)=lower(c.choice->>'committee') and
                (submission_row.people=1 or r.allows_co_delegation) and
                p.placements < r.assignment_capacity
        ), steps as (
            select w.state, o.id, o.committee, o.preference,
                coalesce((w.state->'counts'->>o.committee)::integer,0) as added,
                coalesce((w.state->'people'->>o.committee)::integer,0) as added_people
            from jsonb_array_elements(candidate_state) w(state)
            cross join lateral (
                select * from options
                union all select null::uuid, null::text, 0::bigint, 0::bigint
            ) o
            where o.id is null or (
                coalesce((w.state->'used'->>o.id::text)::integer,0) < o.remaining
                and (seated->>o.committee)::integer + coalesce((w.state->'people'->>o.committee)::integer,0) + submission_row.people <= 45
            )
        ), expanded as (
            select case when id is null then state else jsonb_build_object(
                'placements', state->'placements' || jsonb_build_array(jsonb_build_object(
                    'representation',id,'submission',submission_row.internal_number,'people',submission_row.people)),
                'used', state->'used' || jsonb_build_object(id::text,coalesce((state->'used'->>id::text)::integer,0)+1),
                'counts', (state->'counts') || jsonb_build_object(committee,added+1),
                'people', (state->'people') || jsonb_build_object(committee,added_people+submission_row.people),
                'preference', (state->>'preference')::bigint+preference,
                'balance', (state->>'balance')::numeric + (
                    2*((occupied->>committee)::numeric+added)+1
                ) / power((capacity->>committee)::numeric,2)
            ) end as state
            from steps
        )
        select jsonb_agg(state order by assigned desc, balance, preference desc, stable_order)
        into candidate_state from (
            select state, jsonb_array_length(state->'placements') assigned, (state->>'balance')::numeric balance,
                (state->>'preference')::bigint preference, (state->'placements')::text stable_order
            from expanded order by assigned desc, balance, preference desc, stable_order limit 256
        ) best;
    end loop;
    winner := candidate_state->0->'placements';
    insert into delegation.placements (representation, submission, people)
    select representation, submission, people from jsonb_to_recordset(winner) as x(representation uuid, submission bigint, people smallint);
    get diagnostics saved = row_count;
    update delegation.submissions set assignment_checked_at=now() where internal_number=any(examined);
    with results as (
        select s.internal_number, s.folio, p.submission, pref.rank
        from delegation.submissions s left join delegation.placements p on p.submission=s.internal_number
        left join lateral (select min(ord) rank from jsonb_array_elements(s.payload->'preferences')
            with ordinality choice(pref,ord) where pref->'ids' ? p.representation::text) pref on true
        where s.internal_number=any(examined)
    )
    insert into delegation.assignment_runs (actor, examined, placed, ranks, missed)
    select operator_id,cardinality(examined),saved,
        (select jsonb_agg(total order by n) from (
            select n, count(r.rank) total from generate_series(1,rank_count) n
            left join results r on r.rank=n group by n
        ) counts),
        coalesce(array_agg(folio order by internal_number) filter(where submission is null),'{}')
    from results;
    return jsonb_build_object('examined',cardinality(examined),'placed',saved);
end
$$;

-- Las huellas anteriores solo pueden recuperar acuses. No reservan claves ni modifican intentos.
create function delegation.replay_submission(request_key uuid, operator_id uuid, signature text)
returns jsonb language sql stable security definer set search_path='' as $$
    select jsonb_build_object('folio',s.folio,'waitlisted',s.waitlisted,
        'receivedOn',(s.received_at at time zone 'America/Merida')::date)
    from delegation.submissions s
    where s.idempotency_key=request_key and s.fingerprint=signature
        and (operator_id is null or delegation.active_staging_operator(operator_id))
        and operator_id is not distinct from (select a.actor from delegation.panel_audit a
            where a.operation='manual_intake' and a.subject=s.folio::text limit 1)
$$;

create function faculty.replay_submission(request_key uuid, operator_id uuid, signature text)
returns jsonb language sql stable security definer set search_path='' as $$
    select jsonb_build_object('folio',g.folio,'receivedOn',(r.received_at at time zone 'America/Merida')::date)
    from faculty.requests r join faculty.groups g on g.id=r.group_id
    where r.idempotency_key=request_key and r.fingerprint=signature
        and (operator_id is null or delegation.active_staging_operator(operator_id))
        and operator_id is not distinct from r.manual_actor
$$;
revoke all on function delegation.replay_submission(uuid,uuid,text),faculty.replay_submission(uuid,uuid,text)
    from public,anon,authenticated,service_role;
grant execute on function delegation.replay_submission(uuid,uuid,text) to delegation_intake;
grant execute on function faculty.replay_submission(uuid,uuid,text) to faculty_intake;

-- El comprobante se valida fuera de la transacción con los requisitos de la reserva.
alter table delegation.submission_attempts add column receipt_revision text;

do $migration$
declare
    reserve text := pg_get_functiondef('delegation.reserve_attempt(text,uuid,text,uuid,text,boolean,jsonb)'::regprocedure);
    finish text := pg_get_functiondef('delegation.finish_attempt(text,uuid,uuid,jsonb,text[],text)'::regprocedure);
begin
    reserve := replace(reserve, 'previous jsonb;', 'previous jsonb;
    policy jsonb;');
    reserve := replace(reserve,
        'insert into delegation.submission_attempts(api,request_key,edition,operator_id,fingerprint,receipt_path,expires_at)',
        $sql$policy := delegation.settings(target) - 'clabe';
    insert into delegation.submission_attempts(api,request_key,edition,operator_id,fingerprint,receipt_path,expires_at,receipt_revision)$sql$);
    reserve := replace(reserve, $sql$clock_timestamp()+interval '2 minutes') returning$sql$,
        $sql$clock_timestamp()+interval '2 minutes',
        case when has_file then delegation.payment_revision(policy,null) end) returning$sql$);
    reserve := replace(reserve, $sql$delegation.settings(target)->'requirements'$sql$, $sql$policy->'requirements'$sql$);

    finish := replace(finish,
        $sql$attempt.operator_id is null and attempt.receipt_path is not null and not (data ? 'paymentRevision')$sql$,
        $sql$attempt.receipt_path is not null and coalesce(data->>'paymentRevision','') !~ '\S'$sql$);
    -- La revisión del comprobante no incluye la edición, las tarifas ni el cupo.
    finish := replace(finish,
        $sql$failure='invalid_receipt' and attempt.operator_id is null and data ? 'paymentRevision'$sql$,
        $sql$failure in ('invalid_receipt','review_changed') and attempt.operator_id is null$sql$);
    finish := replace(finish,
        $sql$elsif snapshot->>'paymentRevision' is distinct from data->>'paymentRevision' then$sql$,
        $sql$elsif failure='review_changed'
                or (data ? 'paymentRevision' and snapshot->>'paymentRevision' is distinct from data->>'paymentRevision')
                or snapshot->>'edition' is distinct from data->>'edition'
                or (service='faculty' and snapshot->'unitAmount' is distinct from data->'unitAmount')
                or (service='delegation' and (
                    snapshot->'amount' is distinct from data->'amount'
                    or data->'waitlisted' is distinct from to_jsonb(snapshot->>'state'='waitlist')
                    or ((snapshot->>'paymentRequired')::boolean and snapshot->>'amount' is null)
                )) then$sql$);
    finish := replace(finish, '    if attempt.expires_at <= clock_timestamp() then',
        $sql$    if attempt.receipt_path is not null and failure is null then
        -- También cubre la primera configuración de una edición que usaba los valores predeterminados.
        lock table delegation.registration_settings in share mode;
        if attempt.receipt_revision is distinct from
            delegation.payment_revision(delegation.settings(attempt.edition) - 'clabe',null) then
            failure := 'review_changed';
        end if;
    end if;
    -- Esperar los bloqueos en el mismo orden que faculty.register y delegation.submit antes de comprobar el plazo.
    if failure is null and attempt.expires_at > clock_timestamp() then
        if service='faculty' then
            perform 1 from faculty.editions where edition=attempt.edition for share;
            perform pg_advisory_xact_lock(hashtextextended(attempt.edition || request_id::text,0));
            if data->>'kind'='expansion' then
                perform 1 from faculty.groups where edition=attempt.edition and folio=(data->>'folio')::uuid
                    and cancelled_at is null for key share;
            end if;
        elsif service='delegation' and cardinality(digests)>0 then
            perform 1 from delegation.official_codes where digest=any(digests) order by digest for update;
        end if;
    end if;
    if attempt.expires_at <= clock_timestamp() then$sql$);
    if reserve not like '%policy jsonb;%' or reserve not like '%expires_at,receipt_revision)%'
        or reserve not like '%payment_revision(policy,null)%' or reserve not like '%policy->''requirements''%'
        or finish not like $sql$%receipt_path is not null and coalesce(data->>'paymentRevision'%$sql$
        or finish not like $sql$%failure in ('invalid_receipt','review_changed') and attempt.operator_id is null then%$sql$
        or finish not like $sql$%data->'waitlisted' is distinct from to_jsonb%$sql$
        or finish not like '%lock table delegation.registration_settings%' or finish not like '%attempt.receipt_revision%' then
        raise exception 'Cambió el contrato de reserva de comprobantes';
    end if;
    execute reserve;
    execute finish;
end $migration$;
