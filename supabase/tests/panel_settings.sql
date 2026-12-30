-- The backfill trims surrounding Unicode whitespace but rejects it inside a URL.
begin;
alter table delegation.editions disable trigger check_document_paths;
insert into delegation.editions(edition,starts_on,payment_instructions,privacy_url,rules_version,rules_url)
values ('legacy-notice','2027-05-15','Pago',U&'\00A0/aviso-especial/\FEFF','v1',''),
       ('closed-empty','2027-05-15','Pago','','v1',''),
       ('embedded-space','2027-05-15','Pago',U&'/aviso\FEFFlegal/','v1',null);
alter table delegation.editions enable trigger check_document_paths;
update delegation.editions set privacy_url=delegation.document_url(privacy_url,'/privacidad/'), rules_url=null
where edition in ('legacy-notice','embedded-space');
update delegation.editions set rules_url=null where edition='closed-empty';
do $test$
begin
    assert (select privacy_url='' and not is_open from delegation.editions where edition='closed-empty');
    assert not exists(select from delegation.retired_rules_versions where edition='legacy-notice');
    assert (select privacy_url='/aviso-especial/' from delegation.editions where edition='legacy-notice');
    assert (select privacy_url='/privacidad/' from delegation.editions where edition='embedded-space');
    assert delegation.document_url(U&'https://example.org/aviso\00A0legal','')='';
end $test$;
rollback;

begin;
-- Simulate an open edition created before the panel rejected root document links.
alter table delegation.editions disable trigger check_document_paths;
alter table faculty.editions disable trigger check_document_paths;
insert into delegation.editions(edition,is_open,starts_on,payment_instructions,privacy_url,rules_url,rules_version,individual_amount,pair_amount)
values ('settings-test',true,'2027-05-15','Pago','/','/','v1',20000,30000);
insert into faculty.editions(edition,is_open,unit_amount,instructions,privacy_url)
values ('settings-test',true,12500,'Pago de Faculty','/');
alter table delegation.editions enable trigger check_document_paths;
alter table faculty.editions enable trigger check_document_paths;

do $test$
declare
    actor uuid := gen_random_uuid();
    manual_key uuid := gen_random_uuid();
    claim jsonb;
    accepted_key uuid := gen_random_uuid();
    role_name text;
    version_field text;
    documents jsonb;
    config jsonb;
    snapshot jsonb;
    revision text;
    row record;
begin
    insert into auth.users(id,raw_app_meta_data,is_anonymous) values(actor,'{}',false);
    perform set_config('request.jwt.claim.sub',actor::text,true);
    assert not has_function_privilege('anon','public.staging_edition_name()','execute');
    assert has_function_privilege('authenticated','public.staging_edition_name()','execute');
    begin
        perform public.staging_edition_name();
        assert false, 'Se consultó la edición sin un rol del panel';
    exception when insufficient_privilege then null; end;
    assert not has_function_privilege('anon','public.staging_save_settings(text,jsonb,text)','execute');
    assert has_function_privilege('authenticated','public.staging_save_settings(text,jsonb,text)','execute');
    foreach role_name in array array['finance','consultants','technology','secretary_general'] loop
        update auth.users set raw_app_meta_data=jsonb_build_object('panel_role',role_name) where id=actor;
        config := public.staging_registration_settings();
        assert public.staging_edition_name()=config->>'public_name';
        begin
            perform public.staging_save_settings('faculty','{"state":"upcoming"}',config->>'revision');
            assert role_name in ('technology','secretary_general');
        exception when insufficient_privilege then
            assert role_name in ('finance','consultants');
        end;
    end loop;
    assert faculty.status('settings-test')->>'state'='upcoming';

    -- A legacy edition may have Faculty enabled but no shared consent version.
    perform public.staging_save_settings('faculty','{"state":"open"}',public.staging_registration_settings()->>'revision');
    snapshot := delegation.staging_manual_status(actor,1,false);
    assert snapshot->>'open'='true';
    claim := delegation.reserve_submission(manual_key,'settings-test',actor,'manual',false,null);
    update delegation.editions set is_open=false,consent_version=U&'\00A0\FEFF' where edition='settings-test';
    begin
        update delegation.editions set is_open=true where edition='settings-test';
        assert false, 'Se abrió la recepción con una versión de consentimiento vacía';
    exception when check_violation then assert sqlerrm like '%open_versions%'; end;
    assert delegation.staging_manual_status(actor,1,false)='{"open":false,"state":"closed","versionsReady":false}'::jsonb;
    assert delegation.staging_manual_status(actor,2,true)->>'open'='false';
    assert delegation.finish_submission(manual_key,(claim->>'ticket')::uuid,
        snapshot || '{"participants":[{"birthDate":"2012-05-10","email":"test@example.invalid"}],
            "preferences":[],"waitlisted":true,"consent":true}', '{}',null)='{"state":"rejected","error":"closed"}'::jsonb;
    assert delegation.reserve_submission(manual_key,null,actor,null,false,null)='{"state":"rejected"}'::jsonb;
    assert not exists(select from delegation.submissions where idempotency_key=manual_key);
    assert faculty.status('settings-test')->>'state'='closed';
    assert public.staging_panel_snapshot('configuracion')->'faculty' @> '{"is_open":true,"consentReady":false}';
    assert public.staging_panel_snapshot('resumen_presentacion')->'periods' @>
        '[{"name":"Faculty","open":false,"consentReady":false}]';
    perform public.staging_save_settings('faculty','{"state":"upcoming"}',public.staging_registration_settings()->>'revision');
    begin
        perform public.staging_save_settings('faculty','{"state":"open"}',public.staging_registration_settings()->>'revision');
        assert false, 'Se abrió Faculty sin versión de consentimiento';
    exception when raise_exception then assert sqlerrm='faculty_consent_required'; end;
    begin
        update faculty.editions set is_open=true where edition='settings-test';
        assert false, 'Se abrió Faculty directamente sin versión de consentimiento';
    exception when raise_exception then assert sqlerrm='faculty_consent_required'; end;
    assert public.staging_registration_settings()#>>'{faculty,is_open}'='false';
    assert faculty.status('settings-test')->>'state'='upcoming';
    update delegation.editions set consent_version='general-1' where edition='settings-test';
    assert delegation.staging_manual_status(actor,1,false)->>'open'='true';
    assert public.staging_registration_settings()->'faculty' @> '{"is_open":false,"consentReady":true}';

    -- With no registration_settings row the public API already uses the internal key.
    perform public.staging_save_settings('edition','{"public_name":"Ensayo","starts_on":"2027-05-15"}',
        public.staging_registration_settings()->>'revision');
    assert faculty.fees('settings-test')->>'edition'='settings-test';

    -- An existing deployment can have a different frontend identifier.
    update delegation.registration_settings set public_name='SMMUN 2027',display_name=null where edition='settings-test';
    perform public.staging_save_settings('faculty','{"state":"open"}',public.staging_registration_settings()->>'revision');
    perform public.staging_save_settings('delegation','{"state":"closed"}',public.staging_registration_settings()->>'revision');
    assert exists(select from delegation.editions where not is_open and rules_url='/' and privacy_url='/');
    assert exists(select from faculty.editions where is_open and privacy_url='/');
    assert public.staging_panel_snapshot('resumen_presentacion')->'periods' @>
        '[{"name":"Faculty","open":true,"consentReady":true}]';
    -- Reproduce the additional production constraint inside this rolled-back fixture.
    alter table delegation.editions add constraint production_open_requires_complete_settings check (
        not is_open or (individual_amount is not null and pair_amount is not null
        and btrim(payment_instructions)<>'' and finance_email like '%@%.%'
        and (rules_url is null or rules_url like 'https://_%') and (privacy_url='/privacidad/' or privacy_url like 'https://_%')
        and btrim(rules_version)<>'' and btrim(consent_version)<>''));
    assert not has_function_privilege('delegation_intake',
        'delegation.submit(text,uuid,text,text,jsonb,text[],boolean)','execute');
    snapshot := delegation.staging_manual_status(actor,1,false);
    assert delegation.staging_manual_submit(actor,gen_random_uuid(),'manual-closed',null,
        snapshot || '{"participants":[{"birthDate":"2012-05-10","email":"test@example.invalid"}],
            "preferences":[],"waitlisted":true,"consent":true}', '{}') ? 'folio';
    assert not (select is_open from delegation.editions where edition='settings-test');
    begin
        perform public.staging_save_settings('delegation','{"state":"open"}',public.staging_registration_settings()->>'revision');
        assert false, 'Se abrió con documentos y datos incompletos';
    exception when raise_exception then assert sqlerrm='incomplete_delegation_settings'; end;
    perform public.staging_save_settings('payment','{"finance_email":"finance@example.test","clabe":"","instructions":"Grupo","payment_instructions":"Pago"}',
        public.staging_registration_settings()->>'revision');
    perform public.staging_save_settings('documents','{"privacy_version":"","rules_url":"","rules_version":"",
        "privacy_url":"","faculty_privacy_url":"","consent_version":"v1"}',
        public.staging_registration_settings()->>'revision');
    perform public.staging_save_settings('delegation','{"state":"open"}',public.staging_registration_settings()->>'revision');
    assert faculty.status('settings-test')->>'privacyUrl'='/privacidad/';
    assert (select is_open and rules_url is null and rules_version like 'no-rules:%'
        and privacy_url='/privacidad/' and privacy_version='' from delegation.editions where edition='settings-test');
    assert not (delegation.status('settings-test',1,false) ?| array['medicalConsent','guardianConsent']);
    assert public.staging_panel_snapshot('auditoria') @> '[
        {"operation":"settings_faculty","detail":{"state":"upcoming"}},
        {"operation":"settings_faculty","detail":{"state":"open"}},
        {"operation":"settings_delegation","detail":{"state":"closed"}},
        {"operation":"settings_delegation","detail":{"state":"open"}}
    ]';
    revision := public.staging_registration_settings()->>'revision';
    perform public.staging_save_settings('edition','{"public_name":"Modelo 2028","starts_on":"2027-05-15"}',revision);
    assert delegation.status('settings-test')->>'edition'='SMMUN 2027';
    assert faculty.fees('settings-test')->>'edition'='SMMUN 2027';
    begin
        perform public.staging_save_settings('ages','{"min_age":"12","max_age":""}',revision);
        raise exception 'Se sobrescribió una edición más reciente';
    exception when raise_exception then assert sqlerrm='stale_settings'; end;

    for row in select * from (values
        ('edition','{"public_name":"Modelo 2028","starts_on":"2028-02-05"}'),
        ('modalities','{"independent1":"waitlist","independent2":"upcoming","official1":"closed","official2":"auto"}'),
        ('payment','{"finance_email":"finance@example.test","clabe":"012345678901234567","instructions":"Grupo","payment_instructions":"Individual"}'),
        ('receipts','{"max_receipt_bytes":"1250000","receipt_extensions":["jpg","jpeg"]}'),
        ('ages','{"min_age":"12","max_age":"18"}'),
        ('preferences','{"max_committee_preferences":"5","max_delegation_preferences":"12"}'),
        ('roster','{"min_roster_size":"5","min_expansion_size":"2"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v2","consent_version":"v3",
            "privacy_url":"https://example.test/aviso/","faculty_privacy_url":"https://example.test/faculty/"}')
    ) as edits(setting,input) loop
        perform public.staging_save_settings(row.setting,row.input::jsonb,public.staging_registration_settings()->>'revision');
    end loop;

    config := public.staging_registration_settings();
    assert config->>'public_name'='Modelo 2028';
    assert public.staging_edition_name()='Modelo 2028';
    assert config#>>'{delegations,consent_version}'='v3';
    assert config->'modalities'='{"independent1":"waitlist","independent2":"upcoming","official1":"closed"}'::jsonb;
    assert config#>>'{faculty,paymentRevision}'=faculty.status('settings-test')->>'paymentRevision';
    assert faculty.status('settings-test') @> '{"edition":"SMMUN 2027","displayName":"Modelo 2028","clabe":"012345678901234567","instructions":"Grupo",
        "privacyUrl":"https://example.test/faculty/","requirements":{"minRosterSize":5,"minExpansionSize":2,"maxReceiptBytes":1250000,"receiptExtensions":["jpg","jpeg"]}}';
    assert delegation.status('settings-test',1,true)->>'state'='closed';
    assert delegation.status('settings-test',2,false)->>'state'='upcoming';
    snapshot := delegation.status('settings-test',1,false);
    assert snapshot @> '{"state":"waitlist","edition":"SMMUN 2027","displayName":"Modelo 2028","startsOn":"2028-02-05","instructions":"Individual",
        "rulesUrl":"https://example.test/reglamento/","privacyUrl":"https://example.test/aviso/","rulesVersion":"v2",
        "requirements":{"minAge":12,"maxAge":18,"maxCommitteePreferences":5,"maxDelegationPreferences":12,"maxReceiptBytes":1250000}}';

    for row in select * from (values
        ('faculty','{"state":"waitlist"}'),
        ('ages','{"min_age":"19","max_age":"18"}'),
        ('preferences','{"max_committee_preferences":"0","max_delegation_preferences":"3"}'),
        ('payment','{"finance_email":"finance@example.test","clabe":"123","instructions":"otro","payment_instructions":"otro"}'),
        ('receipts','{"max_receipt_bytes":"15","receipt_extensions":["pdf"]}'),
        ('receipts','{"max_receipt_bytes":"1000","receipt_extensions":[]}'),
        ('documents','{"privacy_version":"p1","rules_url":"//example.test","rules_version":"v3","consent_version":"v3",
            "privacy_url":"https://example.test/aviso/","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v2","consent_version":"v3",
            "privacy_url":"https://example.org:bad/notice","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v2","consent_version":"v3",
            "privacy_url":"https://docs.0xＦＦ/aviso","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v2","consent_version":"v3",
            "privacy_url":"https://abcא.example.org/aviso","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v2","consent_version":"v3",
            "privacy_url":"https://example.test/aviso/","faculty_privacy_url":"https://example.org:65536/notice"}'),
        ('documents','{"privacy_version":"p1","rules_url":"/","rules_version":"v3","consent_version":"v3",
            "privacy_url":"https://example.test/aviso/","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v2","consent_version":"v3",
            "privacy_url":"/","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v2","consent_version":"v3",
            "privacy_url":"https://example.test/aviso/","faculty_privacy_url":"/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v3","consent_version":" ",
            "privacy_url":"https://example.test/aviso/","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/reglamento/","rules_version":"v2","consent_version":"\ufeff",
            "privacy_url":"https://example.test/aviso/","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('documents','{"privacy_version":"p1","rules_url":"https://example.test/nuevo/","privacy_url":"https://example.test/aviso/","faculty_privacy_url":"https://example.test/faculty/"}'),
        ('versions','{"rules_version":"v3","consent_version":"v3"}'),
        ('roster','{"min_roster_size":"2"}'),
        ('modalities','{"independent1":"auto","independent2":"open","official1":"closed","official2":"auto"}')
    ) as edits(setting,input) loop
        begin
            perform public.staging_save_settings(row.setting,row.input::jsonb,config->>'revision');
            raise exception 'Se aceptó un valor inválido en %',row.setting;
        exception when invalid_parameter_value or check_violation then null; end;
    end loop;
    begin
        perform public.staging_save_settings('documents','{"privacy_version":"p1","rules_url":"https://example.test/nuevo/","rules_version":"v2",
            "privacy_url":"https://example.test/otro/","faculty_privacy_url":"https://example.test/otro/","consent_version":"v4"}',config->>'revision');
        raise exception 'Se publicó el reglamento sin cambiar la versión';
    exception when raise_exception then assert sqlerrm='rules_version_required'; end;
    assert config=public.staging_registration_settings();

    perform public.staging_save_settings('documents','{"privacy_version":"p1","rules_url":"https://example.test/nuevo/","rules_version":"v3",
        "privacy_url":"https://example.test/aviso/","faculty_privacy_url":"https://example.test/faculty/","consent_version":"v3"}',config->>'revision');
    config := public.staging_registration_settings();
    -- Both the initial version and a version published without any submissions are retired.
    foreach revision in array array['v1','v2'] loop
        begin
            perform public.staging_save_settings('documents',jsonb_build_object(
                'privacy_version','p1',
                'rules_url','https://example.test/tercero/','rules_version',revision,'consent_version','v3',
                'privacy_url','https://example.test/otro/','faculty_privacy_url','https://example.test/otro/'),config->>'revision');
            raise exception 'Se reutilizó una versión del reglamento';
        exception when raise_exception then assert sqlerrm='rules_version_reused'; end;
    end loop;
    assert config=public.staging_registration_settings();
    assert delegation.status('settings-test',1,false) @> '{"rulesUrl":"https://example.test/nuevo/","rulesVersion":"v3"}';
    assert delegation.submit('settings-test',gen_random_uuid(),'old rules',null,
        snapshot || '{"participants":[{}],"waitlisted":true,"consent":true}', '{}')->>'error'='review_changed';
    snapshot := delegation.status('settings-test',1,false);
    assert delegation.submit('settings-test',accepted_key,'accepted notice',null,
        (snapshot - 'privacyUrl') || '{"participants":[{"birthDate":"2012-05-10","email":"test@example.invalid"}],
            "preferences":[],"waitlisted":true,"consent":true}', '{}') ? 'folio';
    perform public.staging_save_settings('documents','{"privacy_version":"p1","rules_url":"https://example.test/nuevo/","rules_version":"v3",
        "privacy_url":"https://example.test/nuevo-aviso/","faculty_privacy_url":"https://example.test/faculty/","consent_version":"v3"}',config->>'revision');
    assert exists(select from delegation.submissions where idempotency_key=accepted_key
        and privacy_url='https://example.test/aviso/' and consent_version='v3' and payload->>'consentVersion'=snapshot->>'consentVersion');
    assert delegation.submit('settings-test',gen_random_uuid(),'old notice',null,
        snapshot || '{"participants":[{}],"waitlisted":true,"consent":true}', '{}')->>'error'='review_changed';
    assert config#>>'{faculty,paymentRevision}'=faculty.status('settings-test')->>'paymentRevision';

    config := public.staging_registration_settings();
    snapshot := delegation.status('settings-test',1,false);
    perform public.staging_save_settings('documents','{"privacy_version":"p1","rules_url":"https://example.test/nuevo/","rules_version":"v3",
        "privacy_url":"https://example.test/nuevo-aviso/","faculty_privacy_url":"https://example.test/nuevo-faculty/","consent_version":"v3"}',config->>'revision');
    assert snapshot=delegation.status('settings-test',1,false);
    assert config#>>'{faculty,paymentRevision}' <> faculty.status('settings-test')->>'paymentRevision';
    assert public.staging_registration_settings()#>>'{faculty,paymentRevision}'=faculty.status('settings-test')->>'paymentRevision';

    config := public.staging_registration_settings();
    perform public.staging_save_settings('documents','{"privacy_version":"p1","rules_url":"https://example.test/nuevo/","rules_version":"v3",
        "privacy_url":"https://example.test/nuevo-aviso/","faculty_privacy_url":"https://example.test/nuevo-faculty/","consent_version":"v4"}',config->>'revision');
    assert snapshot->>'consentVersion' <> delegation.status('settings-test',1,false)->>'consentVersion';
    assert config#>>'{faculty,paymentRevision}' <> faculty.status('settings-test')->>'paymentRevision';
    assert public.staging_registration_settings()#>>'{faculty,paymentRevision}'=faculty.status('settings-test')->>'paymentRevision';
    config := public.staging_registration_settings();
    perform public.staging_save_settings('modalities',
        '{"independent1":"auto","independent2":"auto","official1":"auto","official2":"auto"}',config->>'revision');
    assert not exists(select from delegation.modality_limits where edition='settings-test');
    assert exists(select from delegation.panel_audit where subject='settings-test' and operation='settings_payment' and detail->'fields' ? 'finance_email' and not detail ? 'finance_email');

    revision := public.staging_registration_settings()->>'revision';
    perform public.staging_panel_action('tariffs','',jsonb_build_object(
        'individual',21000,'pair',30000,'faculty',12500,'expected',revision));
    begin
        perform public.staging_panel_action('tariffs','',jsonb_build_object(
            'individual',20000,'pair',30000,'faculty',15000,'expected',revision));
        assert false, 'Se sobrescribió una tarifa con una revisión anterior';
    exception when raise_exception then assert sqlerrm='stale_settings'; end;
    begin
        perform public.staging_panel_action('tariffs','','{"individual":20000,"pair":30000,"faculty":15000}');
        assert false, 'Se guardaron tarifas sin revisión';
    exception when raise_exception then assert sqlerrm='stale_settings'; end;
    assert faculty.fees('settings-test') @> '{"individual":21000,"codelegation":30000,"officialPerPerson":12500}';
    assert not exists(select from delegation.panel_audit where operation='tariffs' and detail ? 'expected');

    -- One supplementary character takes two of the intake API's 1000 UTF-16 units.
    documents := '{"privacy_version":"p1","rules_url":"https://example.test/nuevo/","privacy_url":"https://example.test/nuevo-aviso/","faculty_privacy_url":"https://example.test/nuevo-faculty/",
        "rules_version":"v3","consent_version":"v4"}';
    foreach version_field in array array['privacy_version'] loop
        snapshot := delegation.status('settings-test',1,false);
        documents := documents || jsonb_build_object(version_field,'Actualizado');
        perform public.staging_save_settings('documents',documents,public.staging_registration_settings()->>'revision');
        assert snapshot->>'consentVersion' <> delegation.status('settings-test',1,false)->>'consentVersion';
        assert exists(select from delegation.panel_audit where subject='settings-test'
            and operation='settings_documents' and detail=jsonb_build_object('fields',array[version_field]));
    end loop;
    revision := public.staging_registration_settings()->>'revision';
    foreach version_field in array array['rules_version','consent_version'] loop
        begin
            perform public.staging_save_settings('documents',
                documents || jsonb_build_object(version_field,repeat('a',999)||'😀'),revision);
            assert false, 'Se aceptó una versión de más de 1000 unidades UTF-16';
        exception when invalid_parameter_value then null; end;
    end loop;
    perform public.staging_save_settings('documents',documents || jsonb_build_object(
        'rules_version',repeat('a',998)||'😀','consent_version',repeat('😀',500)),revision);
    assert delegation.status('settings-test',1,false)->>'rulesVersion'=repeat('a',998)||'😀';
    -- Faculty and Delegations may publish the same version without affecting one another.
    snapshot := delegation.status('settings-test',1,false);
    revision := faculty.status('settings-test')->>'paymentRevision';
    documents := '{"rules_url":"https://example.test/faculty-rules","rules_version":"v2",
        "privacy_url":"https://example.test/nuevo-faculty/","privacy_version":"p2"}';
    perform public.staging_save_settings('faculty_documents',documents,public.staging_registration_settings()->>'revision');
    assert faculty.status('settings-test') @> '{"rulesUrl":"https://example.test/faculty-rules","rulesVersion":"v2"}';
    assert revision <> faculty.status('settings-test')->>'paymentRevision';
    assert snapshot=delegation.status('settings-test',1,false);
    revision := faculty.status('settings-test')->>'paymentRevision';
    documents := documents || '{"privacy_version":"p3"}';
    perform public.staging_save_settings('faculty_documents',documents,public.staging_registration_settings()->>'revision');
    assert revision <> faculty.status('settings-test')->>'paymentRevision';
    assert snapshot=delegation.status('settings-test',1,false);
    begin
        perform public.staging_save_settings('faculty_documents',documents || '{"rules_url":"https://example.test/b"}',
            public.staging_registration_settings()->>'revision');
        assert false;
    exception when raise_exception then assert sqlerrm='rules_version_required'; end;
    perform public.staging_save_settings('faculty_documents',documents || '{"rules_url":"","rules_version":""}',
        public.staging_registration_settings()->>'revision');
    assert faculty.status('settings-test')->>'rulesUrl' is null;
    begin
        perform public.staging_save_settings('faculty_documents',documents,public.staging_registration_settings()->>'revision');
        assert false;
    exception when raise_exception then assert sqlerrm='rules_version_reused'; end;
    assert snapshot=delegation.status('settings-test',1,false);
    revision := faculty.status('settings-test')->>'paymentRevision';
    perform public.staging_save_settings('documents','{"rules_url":"","rules_version":"","privacy_url":"",
        "privacy_version":"d9"}'::jsonb || jsonb_build_object('consent_version',
        public.staging_registration_settings()#>>'{delegations,consent_version}'),public.staging_registration_settings()->>'revision');
    assert revision=faculty.status('settings-test')->>'paymentRevision';
    assert delegation.status('settings-test',1,false)->>'rulesUrl' is null;
    assert exists(select from delegation.panel_audit where operation='settings_faculty_documents'
        and detail->'fields' ? 'rules_url' and not detail ? 'rules_url');
end $test$;
rollback;
