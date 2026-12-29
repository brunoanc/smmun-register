-- Preserve historical data and the shared consent/version checks.
-- Only production has this extra opening constraint. Replace it atomically.
do $migration$
declare
    routine text := pg_get_functiondef('delegation.snapshot(text,integer)'::regprocedure);
    fields text := $sql$'medicalConsent',e.medical_consent,'guardianConsent',e.guardian_consent$sql$;
begin
    if strpos(routine,fields)=0 then raise exception 'Unexpected delegation.snapshot definition'; end if;
    execute regexp_replace(routine, ',[[:space:]]*' || replace(fields,'.','[.]'), '');
    if exists (select from pg_constraint where conrelid='delegation.editions'::regclass
               and conname='production_open_requires_complete_settings') then
        alter table delegation.editions
            drop constraint production_open_requires_complete_settings,
            add constraint production_open_requires_complete_settings check (
                not is_open or (individual_amount is not null and pair_amount is not null
                and btrim(payment_instructions)<>'' and finance_email like '%@%.%'
                and (rules_url is null or rules_url like 'https://_%')
                and (privacy_url='/privacidad/' or privacy_url like 'https://_%')
                and btrim(rules_version)<>''
                and btrim(consent_version)<>''));
    end if;
end $migration$;

create or replace function public.staging_save_settings(setting text, input jsonb, expected text)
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
            'privacy_version']
    end;
    if fields is null or jsonb_typeof(input) is distinct from 'object'
        or not (input ?& fields) or input - fields <> '{}'::jsonb then
        raise invalid_parameter_value;
    end if;
    foreach name in array fields loop
        if name='receipt_extensions' then continue; end if;
        value := input->>name;
        if jsonb_typeof(input->name) <> 'string' or value <> btrim(value)
            or (delegation.js_trim(value) = '' and setting <> 'documents' and name not in ('clabe','max_age','instructions')) then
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
        if setting='documents' then
            if delegation.js_trim(input->>'consent_version')='' and
                ((previous#>>'{delegations,is_open}')::boolean or (previous#>>'{faculty,is_open}')::boolean) then
                raise invalid_parameter_value;
            end if;
            -- Older clients require a nonempty review token even without a rules document.
            if input->>'rules_url'='' then
                if delegation.js_trim(input->>'rules_version')='' or
                    (nullif(previous#>>'{delegations,rules_url}','') is not null and
                     input->>'rules_version'=previous#>>'{delegations,rules_version}') then
                    input := jsonb_set(input,'{rules_version}',to_jsonb(case
                        when nullif(previous#>>'{delegations,rules_url}','') is null and
                            previous#>>'{delegations,rules_version}' like 'no-rules:%'
                        then previous#>>'{delegations,rules_version}'
                        else 'no-rules:' || gen_random_uuid()::text end));
                end if;
            elsif delegation.js_trim(input->>'rules_version')='' or input->>'rules_version' like 'no-rules:%' then
                raise exception 'rules_version_required';
            end if;
            foreach name in array array['privacy_url','faculty_privacy_url'] loop
                if input->>name='' then
                    input := jsonb_set(input,array[name],to_jsonb('/privacidad/'::text));
                end if;
            end loop;
        end if;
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
                and (rules_url is null or (rules_url like 'https://_%' and delegation.document_url(rules_url,'')=rules_url))
                and (privacy_url in ('','/privacidad/') or (privacy_url like 'https://_%' and delegation.document_url(privacy_url,'')=privacy_url))
                and (rules_url is null or delegation.js_trim(rules_version)<>'')
                and delegation.js_trim(consent_version)<>''
            ) then raise exception 'incomplete_delegation_settings'; end if;
            if value='open' then
                update delegation.editions set rules_version='no-rules:' || gen_random_uuid()::text
                where edition=target and rules_url is null and delegation.js_trim(rules_version)='';
                update delegation.editions set privacy_url='/privacidad/' where edition=target and privacy_url='';
            end if;
            update delegation.editions set is_open=value='open', upcoming=value='upcoming' where edition=target;
        else
            if value='open' then
                update faculty.editions set privacy_url='/privacidad/' where edition=target and privacy_url is null;
            end if;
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
            if name <> 'rules_url' and value='/privacidad/' then continue; end if;
            if value <> delegation.document_url(value,'') or (value <> '' and value not like 'https://_%') then
                raise invalid_parameter_value;
            end if;
        end loop;
        update delegation.editions set privacy_url=input->>'privacy_url', rules_url=nullif(input->>'rules_url',''),
            privacy_version=input->>'privacy_version', rules_version=input->>'rules_version', consent_version=input->>'consent_version'
        where edition=target;
        update faculty.editions set privacy_url=nullif(input->>'faculty_privacy_url','') where edition=target;
    end if;

    insert into delegation.panel_audit(actor,operation,subject,detail)
    values (actor,'settings_' || setting,target,
        case when setting in ('delegation','faculty') then jsonb_build_object('state',input->>'state')
            else jsonb_build_object('fields',fields) end);
end $$;
