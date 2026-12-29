-- The public site checks edition against its deployed configuration before showing forms or fees.
alter table delegation.registration_settings add column display_name text
    check (display_name ~ '\S' and display_name = btrim(display_name) and length(display_name) <= 254);

-- Match JavaScript trim() and \s independently of the database locale.
create function delegation.js_whitespace() returns text
language sql immutable set search_path='' as $$
    select E' \t\n\r\f\013\u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005'
        || E'\u2006\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF'
$$;

create function delegation.js_trim(value text) returns text
language sql immutable strict set search_path='' as $$
    select btrim(value, delegation.js_whitespace())
$$;

-- Legacy delegations can contain arbitrary text. Use the notice shown by the public form.
create function delegation.document_url(value text, fallback text) returns text
language plpgsql immutable strict set search_path='' as $$
declare
    url text := delegation.js_trim(value);
    parts text[];
begin
    if translate(url,delegation.js_whitespace(),'') <> url then return fallback; end if;
    if url ~ '^/[^/\\][^\\]*$' then return url; end if;
    -- PostgreSQL has no IDNA validator. Require ASCII hostnames for scripts outside Latin-1.
    parts := regexp_match(url collate "C",
        '^https?://([a-z0-9À-ÖØ-öø-ÿ._-]+|\[[a-f0-9:.]+\])(?::([0-9]{1,5}))?(?:[/?#][^\\]*)?$', 'i');
    if parts is null or parts[2]::integer > 65535 then return fallback; end if;
    -- A hostname using Punycode must be supplied entirely in ASCII.
    if parts[1] ~* '(^|\.)xn--' and octet_length(parts[1]) <> length(parts[1]) then return fallback; end if;
    if left(parts[1],1)='[' then
        if strpos(parts[1],':')=0 or not pg_input_is_valid(btrim(parts[1],'[]'),'inet') then return fallback; end if;
    elsif parts[1] ~* '(^|\.)([0-9]+|0x[0-9a-f]*)\.?$' then
        -- Browsers interpret a numeric final label as an IPv4 address.
        if parts[1] !~ '^(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){3}$'
            or not pg_input_is_valid(parts[1],'inet') then return fallback; end if;
    end if;
    return url;
end $$;
revoke all on function delegation.js_whitespace(), delegation.js_trim(text),
    delegation.document_url(text,text) from public,anon,authenticated,service_role;
grant execute on function delegation.js_whitespace(), delegation.js_trim(text),
    delegation.document_url(text,text) to postgres;

-- Close legacy editions whose versions the public form treats as empty.
update delegation.editions set is_open=false
where is_open and (delegation.js_trim(rules_version) = '' or delegation.js_trim(consent_version) = '');
alter table delegation.editions
    drop constraint open_versions,
    add constraint open_versions check (not is_open or
        (delegation.js_trim(rules_version) <> '' and delegation.js_trim(consent_version) <> ''));

-- Older editions allowed '/'. Reject new root links without blocking unrelated updates.
create function delegation.check_document_paths() returns trigger
language plpgsql set search_path='' as $$
begin
    -- Cleaning up a legacy rules link must not assign a notice to a closed edition.
    if tg_op='UPDATE' and not new.is_open and new.privacy_url is not distinct from old.privacy_url then
        null;
    elsif new.privacy_url='/' and (tg_op='INSERT' or old.privacy_url is distinct from '/') then
        raise check_violation using message='Invalid privacy_url: /';
    elsif tg_table_schema='delegation' and delegation.js_trim(new.privacy_url) !~* '^[a-z][a-z0-9+.-]*:' then
        new.privacy_url := delegation.document_url(new.privacy_url,'/privacidad/');
    elsif new.privacy_url <> delegation.document_url(new.privacy_url,'') then
        raise check_violation using message='Invalid privacy_url';
    end if;
    if tg_table_schema='delegation' then
        if new.rules_url='/' and (tg_op='INSERT' or old.rules_url is distinct from '/') then
            raise check_violation using message='Invalid rules_url: /';
        end if;
    end if;
    return new;
end $$;
revoke all on function delegation.check_document_paths() from public,anon,authenticated,service_role;

create trigger check_document_paths before insert or update of privacy_url,rules_url on delegation.editions
    for each row execute function delegation.check_document_paths();
create trigger check_document_paths before insert or update of privacy_url on faculty.editions
    for each row execute function delegation.check_document_paths();

-- Preserve existing forms until a notice changes. Restoring a previous URL also needs fresh consent.
alter table delegation.editions add column notice_revision uuid;
alter table faculty.editions add column notice_revision uuid;

-- Keep the configured version and notice URL accepted under the edition lock.
alter table delegation.submissions
    add column consent_version text,
    add column privacy_url text;
alter table faculty.requests
    add column consent_version text,
    add column notice_revision uuid,
    add column privacy_url text;

create function delegation.record_consent_version() returns trigger
language plpgsql set search_path='' as $$
begin
    select consent_version,privacy_url into strict new.consent_version,new.privacy_url
    from delegation.editions where edition=new.edition and delegation.js_trim(consent_version) <> '';
    if tg_table_schema='faculty' then
        select notice_revision,privacy_url into new.notice_revision,new.privacy_url
        from faculty.editions where edition=new.edition;
    end if;
    return new;
end $$;
revoke all on function delegation.record_consent_version() from public,anon,authenticated,service_role;

create trigger record_consent_version before insert on delegation.submissions
    for each row when (new.payload->'consent'='true'::jsonb) execute function delegation.record_consent_version();
create trigger record_consent_version before insert on faculty.requests
    for each row when (new.consent) execute function delegation.record_consent_version();

create function delegation.revise_notice() returns trigger
language plpgsql set search_path='' as $$
begin
    new.notice_revision := gen_random_uuid();
    if tg_table_schema='delegation' then
        if old.consent_version is distinct from new.consent_version then
            update faculty.editions set notice_revision=new.notice_revision where edition=new.edition;
        end if;
    end if;
    return new;
end $$;
revoke all on function delegation.revise_notice() from public,anon,authenticated,service_role;

create trigger revise_notice before update of privacy_url,consent_version,privacy_version,medical_consent,guardian_consent on delegation.editions
    for each row when (old.privacy_url is distinct from new.privacy_url or old.consent_version <> new.consent_version
        or old.privacy_version is distinct from new.privacy_version
        or old.medical_consent is distinct from new.medical_consent
        or old.guardian_consent is distinct from new.guardian_consent)
    execute function delegation.revise_notice();
create trigger revise_notice before update of privacy_url on faculty.editions
    for each row when (old.privacy_url is distinct from new.privacy_url)
    execute function delegation.revise_notice();

-- A browser can accept absolute URLs outside the SQL validator's supported syntax.
-- Require an explicit correction instead of silently publishing a different notice.
do $migration$
declare
    notice record;
begin
    for notice in
        select 'delegation' as source,edition,privacy_url from delegation.editions
        union all
        select 'faculty',edition,privacy_url from faculty.editions
    loop
        if delegation.js_trim(notice.privacy_url) ~* '^https?://' and delegation.document_url(notice.privacy_url,'')='' then
            raise exception 'Revise %.editions.privacy_url para la edición % antes de migrar.',notice.source,notice.edition;
        end if;
    end loop;
end $migration$;

-- Rotate the revision if normalizing a legacy URL changes the notice on an open form.
update delegation.editions set privacy_url=delegation.document_url(privacy_url,'/privacidad/')
where is_open and privacy_url<>delegation.document_url(privacy_url,'/privacidad/');
update faculty.editions set privacy_url=delegation.document_url(privacy_url,'/privacidad/')
where is_open and privacy_url<>delegation.document_url(privacy_url,'/privacidad/');
update delegation.editions set rules_url=null where rules_url in ('','/');

-- Opening Faculty requires a shared consent version.
create function faculty.check_open_consent() returns trigger
language plpgsql set search_path='' as $$
begin
    if not exists (select from delegation.editions where edition=new.edition and delegation.js_trim(consent_version) <> '') then
        raise exception 'faculty_consent_required';
    end if;
    return new;
end $$;
revoke all on function faculty.check_open_consent() from public,anon,authenticated,service_role;
create trigger check_open_consent after update of is_open on faculty.editions
    for each row when (new.is_open) execute function faculty.check_open_consent();

-- Faculty clients return paymentRevision for every request, including manual intake.
create function faculty.review_revision(base jsonb, settings faculty.editions) returns text
language sql immutable set search_path='' as $$
    select delegation.payment_revision(base,case when settings.notice_revision is null then settings.instructions
        else jsonb_build_array(settings.instructions,settings.notice_revision)::text end)
$$;
revoke all on function faculty.review_revision(jsonb,faculty.editions) from public,anon,authenticated,service_role;
-- Existing security-definer functions keep their owner when supabase_admin applies this migration.
grant execute on function faculty.review_revision(jsonb,faculty.editions) to postgres;

do $migration$
declare
    edit record;
    definition text;
    consent_ready constant text := $sql$exists (
        select from delegation.editions where edition=target and delegation.js_trim(consent_version) <> ''
    )$sql$;
    -- Manual intake requires current versions even when public reception is closed.
    manual_edition constant text := $sql$from delegation.editions where edition=delegation.panel_edition()
        and delegation.js_trim(rules_version) <> '' and delegation.js_trim(consent_version) <> ''$sql$;
begin
    for edit in select * from (values
        -- Reception changes must go through staging_save_settings with the current revision.
        ('delegation.review_action(text,text,jsonb)'::regprocedure,
            $sql$if operation in ('faculty_open','delegation_open') then
        if delegation.staff_role(actor) not in ('technology','secretary_general') then raise insufficient_privilege; end if;
    elsif operation in$sql$, 'if operation in'),
        -- Check both tariff rows before review_action removes the revision from the audit input.
        ('delegation.review_action(text,text,jsonb)'::regprocedure,
            $sql$elsif operation is null or operation not in ('tariffs','waitlist_note') then$sql$,
            $sql$elsif operation='tariffs' then
        perform 1 from delegation.editions where edition=target for update;
        perform 1 from faculty.editions where edition=target for update;
        if not found or input->>'expected' is null
            or input->>'expected' is distinct from public.staging_registration_settings()->>'revision' then
            raise exception 'stale_settings';
        end if;
    elsif operation is distinct from 'waitlist_note' then$sql$),
        ('delegation.snapshot(text,integer)'::regprocedure,
            $sql$'consentVersion',e.consent_version$sql$,
            $sql$'consentVersion',coalesce(e.notice_revision::text,e.consent_version),
            'medicalConsent',e.medical_consent,'guardianConsent',e.guardian_consent,'privacyVersion',e.privacy_version$sql$),
        ('delegation.staging_manual_status(uuid,integer,boolean)'::regprocedure,
            'return delegation.modality_status(',
            'if not exists (select ' || manual_edition || $sql$) then
        return '{"open":false,"state":"closed","versionsReady":false}';
    end if;
    return delegation.modality_status($sql$),
        ('faculty.status(text)'::regprocedure,
            'when f.is_open then', 'when f.is_open and ' || consent_ready || ' then'),
        ('faculty.register(text,uuid,text,text,jsonb,uuid)'::regprocedure,
            'if not manual and settings.is_open is not true then',
            'if (not manual and settings.is_open is not true) or not ' || consent_ready || ' then'),
        ('faculty.status(text)'::regprocedure,
            'delegation.payment_revision(base,f.instructions)', 'faculty.review_revision(base,f)'),
        ('public.staging_panel_snapshot(text)'::regprocedure,
            $sql$'faculty', to_jsonb(f) || jsonb_build_object($sql$,
            $sql$'faculty', to_jsonb(f) || jsonb_build_object('consentReady',delegation.js_trim(d.consent_version) <> '',$sql$),
        ('public.staging_panel_snapshot(text)'::regprocedure,
            $sql$jsonb_build_object('name','Faculty','open', (select is_open from faculty.editions where edition=target))$sql$,
            $sql$(select jsonb_build_object('name','Faculty','open',f.is_open and delegation.js_trim(d.consent_version) <> '',
                'consentReady',delegation.js_trim(d.consent_version) <> '')
                from delegation.editions d left join faculty.editions f using(edition) where d.edition=target)$sql$),
        ('public.staging_panel_snapshot(text)'::regprocedure,
            'delegation.payment_revision(delegation.settings(target),f.instructions)',
            'faculty.review_revision(delegation.settings(target),f)'),
        ('faculty.register(text,uuid,text,text,jsonb,uuid)'::regprocedure,
            'delegation.payment_revision(delegation.settings(target),settings.instructions)',
            'faculty.review_revision(delegation.settings(target),settings)')
    ) as edits(routine,source,replacement) loop
        definition := replace(pg_get_functiondef(edit.routine), E'\r\n', E'\n');
        edit.source := replace(edit.source, E'\r\n', E'\n');
        if strpos(definition,edit.source)=0 then raise exception 'Unexpected definition of %',edit.routine; end if;
        execute replace(definition,edit.source,edit.replacement);
    end loop;
end $migration$;

-- Keep one validation path. Only the authorized manual wrapper may skip public reception.
do $migration$
declare
    body text := pg_get_functiondef('delegation.submit(text,uuid,text,text,jsonb,text[])'::regprocedure);
    source text := 'snapshot := delegation.status(target,people_count,official);';
begin
    if strpos(body,source)=0 or strpos(body,'digests text[])')=0 then
        raise exception 'Unexpected delegation.submit definition';
    end if;
    execute replace(replace(body,'digests text[])','digests text[], manual boolean)'),source,
        'snapshot := case when manual then delegation.modality_status(target,people_count,official)
            else delegation.status(target,people_count,official) end;');
end $migration$;
revoke all on function delegation.submit(text,uuid,text,text,jsonb,text[],boolean)
    from public,anon,authenticated,service_role,delegation_intake;

create or replace function delegation.submit(target text, request_key uuid, request_fingerprint text,
    receipt text, data jsonb, digests text[]) returns jsonb
language sql security definer set search_path='' as $$
    select delegation.submit(target,request_key,request_fingerprint,receipt,data,digests,false)
$$;

create or replace function delegation.staging_manual_submit(operator_id uuid, request_key uuid, fingerprint text,
    receipt text, data jsonb, digests text[]) returns jsonb
language plpgsql security definer set search_path='' as $$
declare
    result jsonb;
    target text := delegation.panel_edition();
begin
    if not delegation.active_staging_operator(operator_id) then raise insufficient_privilege; end if;
    perform 1 from delegation.editions where edition=target and delegation.js_trim(rules_version)<>''
        and delegation.js_trim(consent_version)<>'' for update;
    if not found then return '{"error":"closed"}'; end if;
    result := delegation.submit(target,request_key,fingerprint,receipt,data,digests,true);
    if result ? 'folio' and not coalesce((result->>'replay')::boolean,false) then
        insert into delegation.panel_audit(actor,operation,subject)
        values (operator_id,'manual_intake',result->>'folio');
    end if;
    return result;
end $$;

-- A participant may still be reviewing any earlier version, even if nobody submitted it.
create table delegation.retired_rules_versions (
    edition text not null references delegation.editions on delete cascade,
    version text not null
);
alter table delegation.retired_rules_versions enable row level security;

insert into delegation.retired_rules_versions(edition,version)
select distinct s.edition, s.payload->>'rulesVersion'
from delegation.submissions s join delegation.editions e using (edition)
where s.payload->>'rulesVersion' <> e.rules_version;

create function delegation.retire_rules_version() returns trigger
language plpgsql set search_path='' as $$
begin
    if old.rules_version = new.rules_version then
        raise exception 'rules_version_required';
    end if;
    if exists (select from delegation.retired_rules_versions
        where edition=old.edition and version=new.rules_version) then
        raise exception 'rules_version_reused';
    end if;
    insert into delegation.retired_rules_versions(edition,version) values (old.edition,old.rules_version);
    return new;
end $$;
revoke all on function delegation.retire_rules_version() from public,anon,authenticated,service_role;

create trigger retire_rules_version after update of rules_url,rules_version on delegation.editions
    for each row when (nullif(old.rules_url,'') is distinct from nullif(new.rules_url,'') or old.rules_version <> new.rules_version)
    execute function delegation.retire_rules_version();

create or replace function delegation.settings(target text) returns jsonb
language sql stable security definer set search_path='' as $$
    select jsonb_build_object('edition',coalesce(c.public_name,target),
        'displayName',coalesce(c.display_name,c.public_name,target),'clabe',c.clabe,
        'requirements',jsonb_build_object('maxReceiptBytes',coalesce(c.max_receipt_bytes,10000000),
            'receiptExtensions',coalesce(c.receipt_extensions,array['pdf','jpg','jpeg','png','webp'])))
    from (select target as edition) e left join delegation.registration_settings c using(edition)
$$;

-- Other panel sections only need the name, even when registration is closed.
create function public.staging_edition_name() returns text
language plpgsql stable security definer set search_path='' as $$
begin
    perform delegation.require_staging_operator();
    return delegation.settings(delegation.panel_edition())->>'displayName';
end $$;

-- The manual forms keep their existing snapshot. Editors also need the raw overrides and a revision.
create function public.staging_registration_settings() returns jsonb
language sql stable security definer set search_path='' as $$
    with config as (
        select public.staging_panel_snapshot('configuracion') || jsonb_build_object(
            'public_name', delegation.settings(target)->'displayName',
            'modalities', (select jsonb_object_agg(
                (case when official then 'official' else 'independent' end) || people, state)
                from delegation.modality_limits where edition=target)
        ) as data
        from delegation.panel_edition() target
    )
    select data || jsonb_build_object('revision', md5(data::text)) from config
$$;

create function public.staging_save_settings(setting text, input jsonb, expected text)
returns void language plpgsql security definer set search_path='' as $$
declare
    actor uuid := delegation.require_staging_operator();
    target text := delegation.panel_edition();
    fields text[];
    previous jsonb;
    name text;
    value text;
    modes text[] := array['independent1','independent2','official1','official2'];
    extensions text[];
begin
    if delegation.staff_role(actor) not in ('technology','secretary_general') then
        raise insufficient_privilege;
    end if;

    fields := case setting
        when 'edition' then array['public_name','starts_on']
        when 'delegation' then array['state']
        when 'faculty' then array['state']
        when 'modalities' then modes
        when 'payment' then array['clabe','payment_instructions','instructions','finance_email']
        when 'ages' then array['min_age','max_age']
        when 'preferences' then array['max_committee_preferences','max_delegation_preferences']
        when 'roster' then array['min_roster_size','min_expansion_size']
        when 'receipts' then array['max_receipt_bytes','receipt_extensions']
        when 'documents' then array['rules_url','privacy_url','faculty_privacy_url','rules_version','consent_version',
            'privacy_version','medical_consent','guardian_consent']
    end;
    if fields is null or jsonb_typeof(input) is distinct from 'object'
        or not (input ?& fields) or input - fields <> '{}'::jsonb then
        raise invalid_parameter_value;
    end if;
    foreach name in array fields loop
        if name='receipt_extensions' then continue; end if;
        value := input->>name;
        if jsonb_typeof(input->name) <> 'string' or value <> btrim(value)
            or (delegation.js_trim(value) = '' and name not in ('clabe','max_age','faculty_privacy_url','instructions')) then
            raise invalid_parameter_value;
        end if;
        -- JavaScript counts each supplementary character as two UTF-16 code units.
        if name in ('rules_version','consent_version','privacy_version')
            and length(value) + regexp_count(value collate "C", U&'[\+010000-\+10FFFF]') > 1000 then
            raise invalid_parameter_value;
        end if;
    end loop;

    -- Follow finish_attempt's lock order without blocking foreign key checks on new overrides.
    perform 1 from delegation.editions where edition=target for no key update;
    -- Serialize with direct writers before reading the revision, even for rows not yet created.
    if setting in ('edition','payment','receipts') then
        lock table delegation.registration_settings in share row exclusive mode;
    elsif setting='modalities' then
        lock table delegation.modality_limits in share row exclusive mode;
    end if;
    perform 1 from faculty.editions where edition=target for update;
    if not found then raise exception 'stale_settings'; end if;
    previous := public.staging_registration_settings();
    if expected is null or expected is distinct from previous->>'revision' then
        raise exception 'stale_settings';
    end if;

    -- Record changed field names only. Never persist bank details or legal text in the audit log.
    if setting in ('payment','documents') then
        fields := array(
            select field from unnest(fields) field
            where input->>field is distinct from coalesce(case field
                when 'faculty_privacy_url' then previous#>>'{faculty,privacy_url}'
                when 'instructions' then previous#>>'{faculty,instructions}'
                when 'clabe' then previous#>>'{faculty,clabe}'
                else previous->'delegations'->>field end, '')
        );
    end if;

    if setting in ('delegation','faculty') then
        value := input->>'state';
        if value not in ('open','closed','upcoming') then raise invalid_parameter_value; end if;
        if setting='delegation' then
            if value='open' and not exists (
                select from delegation.editions where edition=target
                and individual_amount is not null and pair_amount is not null
                and delegation.js_trim(payment_instructions)<>'' and finance_email like '%@%.%'
                and rules_url like 'https://_%' and privacy_url like 'https://_%'
                and delegation.document_url(rules_url,'')=rules_url and delegation.document_url(privacy_url,'')=privacy_url
                and delegation.js_trim(rules_version)<>'' and delegation.js_trim(privacy_version)<>''
                and delegation.js_trim(consent_version)<>'' and delegation.js_trim(medical_consent)<>''
                and delegation.js_trim(guardian_consent)<>''
            ) then raise exception 'incomplete_delegation_settings'; end if;
            update delegation.editions set is_open=value='open', upcoming=value='upcoming' where edition=target;
        else
            update faculty.editions set is_open=value='open', upcoming=value='upcoming' where edition=target;
        end if;
    elsif setting='modalities' then
        delete from delegation.modality_limits where edition=target;
        foreach name in array modes loop
            value := input->>name;
            if value <> 'auto' then
                insert into delegation.modality_limits(edition,people,official,state)
                values (target,right(name,1)::smallint,name like 'official%',value);
            end if;
        end loop;
    elsif setting='edition' then
        if input->>'starts_on' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
            raise invalid_parameter_value;
        end if;
        insert into delegation.registration_settings(edition,public_name,display_name)
            values (target,target,input->>'public_name')
            on conflict (edition) do update set display_name=excluded.display_name;
        update delegation.editions set starts_on=(input->>'starts_on')::date where edition=target;
    elsif setting='payment' then
        if input->>'finance_email' !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$' then
            raise invalid_parameter_value;
        end if;
        insert into delegation.registration_settings(edition,public_name,clabe)
            values (target,target,nullif(input->>'clabe',''))
            on conflict (edition) do update set clabe=excluded.clabe;
        update delegation.editions set finance_email=input->>'finance_email',
            payment_instructions=input->>'payment_instructions' where edition=target;
        update faculty.editions set instructions=nullif(input->>'instructions','') where edition=target;
    elsif setting='receipts' then
        extensions := array(select jsonb_array_elements_text(input->'receipt_extensions'));
        if array_position(extensions,null) is not null then raise invalid_parameter_value; end if;
        insert into delegation.registration_settings(edition,public_name,max_receipt_bytes,receipt_extensions)
            values (target,target,(input->>'max_receipt_bytes')::integer,extensions)
            on conflict (edition) do update set max_receipt_bytes=excluded.max_receipt_bytes,
                receipt_extensions=excluded.receipt_extensions;
    elsif setting='ages' then
        update delegation.editions set min_age=(input->>'min_age')::integer,
            max_age=nullif(input->>'max_age','')::integer where edition=target;
    elsif setting='preferences' then
        update delegation.editions set max_committee_preferences=(input->>'max_committee_preferences')::integer,
            max_delegation_preferences=(input->>'max_delegation_preferences')::integer where edition=target;
    elsif setting='roster' then
        update faculty.editions set min_roster_size=(input->>'min_roster_size')::integer,
            min_expansion_size=(input->>'min_expansion_size')::integer where edition=target;
    elsif setting='documents' then
        foreach name in array array['rules_url','privacy_url','faculty_privacy_url'] loop
            value := input->>name;
            if value <> delegation.document_url(value,'') or (value <> '' and value not like 'https://_%') then
                raise invalid_parameter_value;
            end if;
        end loop;
        update delegation.editions set privacy_url=input->>'privacy_url', rules_url=nullif(input->>'rules_url',''),
            privacy_version=input->>'privacy_version', medical_consent=input->>'medical_consent',
            guardian_consent=input->>'guardian_consent', rules_version=input->>'rules_version', consent_version=input->>'consent_version'
        where edition=target;
        update faculty.editions set privacy_url=nullif(input->>'faculty_privacy_url','') where edition=target;
    end if;

    insert into delegation.panel_audit(actor,operation,subject,detail)
    values (actor,'settings_' || setting,target,
        case when setting in ('delegation','faculty') then jsonb_build_object('state',input->>'state')
            else jsonb_build_object('fields',fields) end);
end $$;

revoke all on function public.staging_edition_name(), public.staging_registration_settings(), public.staging_save_settings(text,jsonb,text)
    from public,anon,authenticated,service_role;
grant execute on function public.staging_edition_name(), public.staging_registration_settings(), public.staging_save_settings(text,jsonb,text)
    to authenticated;
