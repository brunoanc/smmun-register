begin;
do $$
declare
    client text := gen_random_uuid()::text;
begin
    insert into delegation.rate_limits(actor,window_start,attempts) values
        (client,statement_timestamp()-interval '61 minutes',5),
        (client,statement_timestamp()-interval '1 hour',3),
        (client,statement_timestamp(),1);
    perform delegation.orphaned_receipts();
    assert (select array_agg(attempts order by window_start) from delegation.rate_limits
        where actor=client)=array[3,1];
end $$;
rollback;

begin;
do $$
declare
    key uuid := gen_random_uuid();
    ticket uuid;
    claim jsonb;
    response jsonb;
begin
    assert not has_table_privilege('anon','delegation.submission_attempts','select');
    assert not has_function_privilege('authenticated','delegation.submission_status(uuid)','execute');
    assert not has_function_privilege('faculty_intake','delegation.reserve_submission(uuid,text,uuid,text,boolean,jsonb)','execute');
    assert not has_function_privilege('faculty_intake','delegation.replay_submission(uuid,uuid,text)','execute');
    assert not has_function_privilege('delegation_intake','faculty.replay_submission(uuid,uuid,text)','execute');
    assert faculty.replay_submission(key,null,'a') is null;
    assert not exists(select from delegation.submission_attempts where request_key=key);
    assert not has_function_privilege('delegation_intake','delegation.submit(text,uuid,text,text,jsonb,text[])','execute');
    assert not has_function_privilege('faculty_intake','faculty.submit(text,uuid,text,text,jsonb)','execute');

    assert delegation.submission_status(key)='{"state":"rejected"}'::jsonb;
    assert delegation.reserve_submission(key,'test',null,'a',false,null)->>'state'='rejected';
    claim := faculty.reserve_submission(key,'test',null,'a',true,null);
    ticket := (claim->>'ticket')::uuid;
    assert ticket is not null and claim->>'path' like 'faculty/%';
    assert faculty.submission_status(key)='{"state":"pending"}'::jsonb;
    assert faculty.reserve_submission(key,'test',null,'a',true,null)='{"state":"pending"}'::jsonb;
    assert faculty.replay_submission(key,null,'a') is null;
    assert faculty.reserve_submission(key,'test',null,'b',true,null)='{"error":"key_conflict"}'::jsonb;
    assert faculty.finish_submission(key,gen_random_uuid(),'{}','{}',null)->>'state'='pending';
    response := faculty.finish_submission(key,ticket,'{"paymentRevision":"v1"}','{}',null);
    assert response='{"state":"rejected","error":"upload_failed"}'::jsonb;
    assert faculty.submission_status(key)='{"state":"rejected"}'::jsonb;

    key := gen_random_uuid();
    response := delegation.reserve_submission(key,'test',null,'birth-date',false,
        '{"error":"ineligible","field":"birthDate","index":1}');
    assert response->>'error'='ineligible';
    assert delegation.reserve_submission(key,'test',null,'birth-date',true,null)=response;

    key := gen_random_uuid();
    claim := delegation.reserve_submission(key,'test',null,'a',false,null);
    update delegation.submission_attempts set expires_at=now()-interval '1 second' where request_key=key;
    assert delegation.submission_status(key)='{"state":"rejected"}'::jsonb;
    assert delegation.finish_submission(key,(claim->>'ticket')::uuid,'{}','{}',null)->>'state'='rejected';
    assert (select expires_at>now()+interval '24 hours' from delegation.submission_attempts where request_key=key);
    update delegation.submission_attempts set expires_at=now()-interval '1 second' where request_key=key;
    perform delegation.orphaned_receipts();
    assert not exists(select from delegation.submission_attempts where request_key=key);
end $$;

-- El panel admite altas con recepción pública cerrada, pero el comprobante debe seguir vigente.
do $$
declare
    staff uuid := gen_random_uuid();
    other_staff uuid := gen_random_uuid();
    claim_folio uuid;
    key uuid := gen_random_uuid();
    claim jsonb;
    result jsonb;
    data jsonb := '{"edition":"staging-2027","kind":"initial","consent":true,"unitAmount":10000,
        "contact":{"institution":"Prueba"},"roster":[{"firstName":"Ana","lastName":"Uno"}]}';
begin
    insert into auth.users(id,raw_app_meta_data,is_anonymous) values(staff,'{"panel_role":"finance"}',false);
    insert into delegation.editions(edition,starts_on,payment_instructions,privacy_url,rules_version)
    values ('staging-2027','2027-05-14','Prueba','/privacidad/','v1');
    insert into faculty.editions(edition,unit_amount,privacy_url) values ('staging-2027',10000,'/privacidad/');

    claim := faculty.reserve_submission(key,'staging-2027',staff,'missing-revision',true,null);
    insert into storage.objects(bucket_id,name) values ('delegation-receipts',claim->>'path');
    result := faculty.finish_submission(key,(claim->>'ticket')::uuid,data,'{}',null);
    assert result='{"state":"rejected","error":"invalid_submission"}'::jsonb;
    assert not exists(select from faculty.requests where idempotency_key=key);

    key := gen_random_uuid();
    claim := delegation.reserve_submission(key,'staging-2027',staff,'missing-revision',true,null);
    insert into storage.objects(bucket_id,name) values ('delegation-receipts',claim->>'path');
    result := delegation.finish_submission(key,(claim->>'ticket')::uuid,'{}','{}',null);
    assert result='{"state":"rejected","error":"invalid_submission"}'::jsonb;

    key := gen_random_uuid();
    claim := faculty.reserve_submission(key,'staging-2027',staff,'pdf',true,null);
    assert claim#>'{requirements,receiptExtensions}' ? 'pdf';
    insert into storage.objects(bucket_id,name) values ('delegation-receipts',claim->>'path');
    update delegation.registration_settings set receipt_extensions='{jpeg,jpg}' where edition='staging-2027';
    result := faculty.finish_submission(key,(claim->>'ticket')::uuid,data,'{}',null);
    assert result='{"state":"rejected","error":"review_changed"}'::jsonb;
    assert not exists(select from faculty.requests where idempotency_key=key);
    assert faculty.reserve_submission(key,null,staff,null,false,null)='{"state":"rejected"}'::jsonb;

    key := gen_random_uuid();
    claim := delegation.reserve_submission(key,'staging-2027',staff,'large',true,null);
    insert into storage.objects(bucket_id,name) values ('delegation-receipts',claim->>'path');
    update delegation.registration_settings set max_receipt_bytes=1000000 where edition='staging-2027';
    result := delegation.finish_submission(key,(claim->>'ticket')::uuid,'{}','{}',null);
    assert result='{"state":"rejected","error":"review_changed"}'::jsonb;

    perform set_config('request.jwt.claim.sub',staff::text,true);
    update faculty.editions set instructions='Transferencia de prueba' where edition='staging-2027';
    assert public.staging_panel_snapshot('configuracion')->'faculty' @>
        '{"clabe":null,"instructions":"Transferencia de prueba"}';
    data := data || jsonb_build_object('paymentRevision',
        public.staging_panel_snapshot('configuracion')#>>'{faculty,paymentRevision}');
    assert data->>'paymentRevision' is not null;
    key := gen_random_uuid();
    claim := faculty.reserve_submission(key,'staging-2027',staff,'old-notice',true,null);
    insert into storage.objects(bucket_id,name) values ('delegation-receipts',claim->>'path');
    update faculty.editions set privacy_url='/nuevo-aviso/' where edition='staging-2027';
    result := faculty.finish_submission(key,(claim->>'ticket')::uuid,data,'{}',null);
    assert result->>'error'='review_changed' and result->>'state'='rejected';
    assert not exists(select from faculty.requests where idempotency_key=key);
    data := data || jsonb_build_object('paymentRevision',
        public.staging_panel_snapshot('configuracion')#>>'{faculty,paymentRevision}');

    update delegation.editions set consent_version='manual-v2' where edition='staging-2027';
    assert faculty.staging_manual_submit(staff,gen_random_uuid(),'old-consent','faculty/'||gen_random_uuid(),data)
        ->>'error'='review_changed';
    data := data || jsonb_build_object('paymentRevision',
        public.staging_panel_snapshot('configuracion')#>>'{faculty,paymentRevision}');

    update delegation.registration_settings set clabe='012345678901234567' where edition='staging-2027';
    assert public.staging_panel_snapshot('configuracion')#>>'{faculty,clabe}'='012345678901234567';
    key := gen_random_uuid();
    claim := faculty.reserve_submission(key,'staging-2027',staff,'old-account',true,null);
    insert into storage.objects(bucket_id,name) values ('delegation-receipts',claim->>'path');
    result := faculty.finish_submission(key,(claim->>'ticket')::uuid,data,'{}',null);
    assert result->>'error'='review_changed' and result->>'state'='rejected';
    assert not exists(select from faculty.requests where idempotency_key=key);

    data := data || jsonb_build_object('paymentRevision',
        public.staging_panel_snapshot('configuracion')#>>'{faculty,paymentRevision}');
    key := gen_random_uuid();
    claim := faculty.reserve_submission(key,'staging-2027',staff,'jpeg',true,null);
    assert claim#>>'{requirements,maxReceiptBytes}'='1000000';
    insert into storage.objects(bucket_id,name) values ('delegation-receipts',claim->>'path');
    update delegation.registration_settings set receipt_extensions='{jpg,jpeg}' where edition='staging-2027';
    result := faculty.finish_submission(key,(claim->>'ticket')::uuid,data,'{}',null);
    assert result->>'folio' is not null;
    insert into auth.users(id,raw_app_meta_data,is_anonymous) values(other_staff,'{"panel_role":"finance"}',false);
    assert faculty.replay_submission(key,staff,'jpeg')=result;
    assert exists(select from faculty.requests where idempotency_key=key and consent_version='manual-v2');
    assert faculty.replay_submission(key,other_staff,'jpeg') is null;
    assert faculty.replay_submission(key,null,'jpeg') is null;
    assert faculty.replay_submission(key,staff,'other') is null;
    insert into delegation.submissions(edition,idempotency_key,fingerprint,payload,waitlisted,payment_status)
    values('staging-2027',key,'old','{"participants":[{}]}',false,'in_review') returning folio into claim_folio;
    insert into delegation.panel_audit(actor,operation,subject) values(staff,'manual_intake',claim_folio::text);
    assert delegation.replay_submission(key,staff,'old')->>'folio'=claim_folio::text;
    assert delegation.replay_submission(key,other_staff,'old') is null;
    assert delegation.replay_submission(key,null,'old') is null;
end $$;

-- Una relajación temporal durante la reserva no debe validar archivos bajo otra política.
do $$
declare
    faculty_key uuid := gen_random_uuid();
    delegation_key uuid := gen_random_uuid();
    faculty_claim jsonb;
    delegation_claim jsonb;
    faculty_status jsonb;
    delegation_status jsonb;
    result jsonb;
begin
    update faculty.editions set instructions='Pago de prueba',min_roster_size=1,is_open=true where edition='staging-2027';
    update delegation.editions set is_open=true,individual_amount=10000 where edition='staging-2027';
    insert into catalog.representations(edition,committee,representation_name,representation_type,allows_co_delegation)
    values ('staging-2027','CSNU','México','País',false);
    faculty_status := faculty.status('staging-2027');
    delegation_status := delegation.status('staging-2027',1,false);
    assert delegation_status->>'paymentRequired'='true';
    update delegation.registration_settings set max_receipt_bytes=4000000 where edition='staging-2027';
    faculty_claim := faculty.reserve_submission(faculty_key,'staging-2027',null,'large',true,null);
    delegation_claim := delegation.reserve_submission(delegation_key,'staging-2027',null,'large',true,null);
    assert faculty_claim#>>'{requirements,maxReceiptBytes}'='4000000';
    assert delegation_claim->'requirements'=faculty_claim->'requirements';
    insert into storage.objects(bucket_id,name) values
        ('delegation-receipts',faculty_claim->>'path'),('delegation-receipts',delegation_claim->>'path');
    update delegation.registration_settings set max_receipt_bytes=1000000 where edition='staging-2027';
    assert faculty_status=faculty.status('staging-2027');
    assert delegation_status=delegation.status('staging-2027',1,false);
    result := faculty.finish_submission(faculty_key,(faculty_claim->>'ticket')::uuid,
        faculty_status || '{"kind":"initial","consent":true,"contact":{"email":"ana@example.invalid"},
            "roster":[{"firstName":"Ana","lastName":"Uno"}]}'::jsonb,'{}',null);
    assert result=jsonb_build_object('state','rejected','error','review_changed','status',faculty_status);
    assert faculty.reserve_submission(faculty_key,'staging-2027',null,'large',true,null)=result;
    result := delegation.finish_submission(delegation_key,(delegation_claim->>'ticket')::uuid,
        delegation_status || '{"participants":[{"birthDate":"2010-01-01","email":"ana@example.invalid"}],
            "waitlisted":false,"consent":true}'::jsonb || jsonb_build_object('preferences',jsonb_build_array(
            jsonb_build_object('committee','CSNU','ids',jsonb_build_array(delegation_status#>>'{options,0,id}')))),'{}',null);
    assert result='{"state":"rejected","error":"review_changed"}'::jsonb;
    assert not exists(select from faculty.requests where idempotency_key=faculty_key);
    assert not exists(select from delegation.submissions where idempotency_key=delegation_key);

    -- El archivo inválido no debe ocultar un cambio de cuota durante la carga.
    faculty_key := gen_random_uuid();
    faculty_claim := faculty.reserve_submission(faculty_key,'staging-2027',null,'invalid',true,null);
    update faculty.editions set unit_amount=unit_amount+1 where edition='staging-2027';
    result := faculty.finish_submission(faculty_key,(faculty_claim->>'ticket')::uuid,faculty_status,'{}','invalid_receipt');
    assert result=jsonb_build_object('state','rejected','error','review_changed','status',faculty.status('staging-2027'));
    assert faculty.reserve_submission(faculty_key,'staging-2027',null,'invalid',true,null)=result;

    -- Incluso sin tarifa publicada, pasar a espera cambia la revisión aunque ambos importes sean nulos.
    update delegation.editions set individual_amount=null where edition='staging-2027';
    delegation_status := delegation.status('staging-2027',1,false);
    delegation_key := gen_random_uuid();
    delegation_claim := delegation.reserve_submission(delegation_key,'staging-2027',null,'invalid',true,null);
    insert into delegation.modality_limits values ('staging-2027',1,false,'waitlist');
    result := delegation.finish_submission(delegation_key,(delegation_claim->>'ticket')::uuid,
        delegation_status || '{"participants":[{}],"waitlisted":false}'::jsonb,'{}','invalid_receipt');
    assert result='{"state":"rejected","error":"review_changed"}'::jsonb;
    assert delegation.reserve_submission(delegation_key,'staging-2027',null,'invalid',true,null)=result;

    -- El cierre de la convocatoria o de la modalidad prevalece sobre un cambio de comprobante.
    delete from delegation.modality_limits where edition='staging-2027' and people=1 and not official;
    update delegation.editions set individual_amount=10000 where edition='staging-2027';
    faculty_status := faculty.status('staging-2027');
    delegation_status := delegation.status('staging-2027',1,false);
    assert faculty_status->>'open'='true' and delegation_status->>'paymentRequired'='true';
    faculty_key := gen_random_uuid();
    delegation_key := gen_random_uuid();
    faculty_claim := faculty.reserve_submission(faculty_key,'staging-2027',null,'closing',true,null);
    delegation_claim := delegation.reserve_submission(delegation_key,'staging-2027',null,'closing',true,null);
    insert into storage.objects(bucket_id,name) values
        ('delegation-receipts',faculty_claim->>'path'),('delegation-receipts',delegation_claim->>'path');
    update delegation.registration_settings set max_receipt_bytes=500000 where edition='staging-2027';
    update faculty.editions set is_open=false where edition='staging-2027';
    insert into delegation.modality_limits values ('staging-2027',1,false,'closed');
    result := faculty.finish_submission(faculty_key,(faculty_claim->>'ticket')::uuid,faculty_status,'{}',null);
    assert result='{"state":"rejected","error":"closed"}'::jsonb;
    assert faculty.reserve_submission(faculty_key,'staging-2027',null,'closing',true,null)=result;
    result := delegation.finish_submission(delegation_key,(delegation_claim->>'ticket')::uuid,
        delegation_status || '{"participants":[{}],"waitlisted":false}'::jsonb,'{}',null);
    assert result='{"state":"rejected","error":"closed"}'::jsonb;
    assert delegation.reserve_submission(delegation_key,'staging-2027',null,'closing',true,null)=result;
end $$;
rollback;
