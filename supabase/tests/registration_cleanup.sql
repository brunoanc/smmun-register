begin;
insert into delegation.editions values ('cleanup-test',false,'2027-05-14',10000,20000,
    'Prueba','finanzas@example.test','https://example.test','v1','https://example.test','v1','v1','Prueba','Prueba');
insert into faculty.editions values ('cleanup-test',false,10000,'Prueba','https://example.test','v1');
insert into mail.settings values ('cleanup-test','live');
do $$
declare
    staff uuid:=gen_random_uuid();
    institution uuid;
    preview jsonb;
    catalog_before bigint:=(select count(*) from catalog.representations);
begin
    assert not has_function_privilege('anon','public.clear_registrations(text,jsonb)','execute');
    perform set_config('request.jwt.claim.sub',staff::text,true);
    insert into auth.users(id,raw_app_meta_data,is_anonymous) values(staff,'{"panel_role":"technology"}',false);
    assert public.registration_cleanup_preview() is null;
    begin
        perform public.clear_registrations('BORRAR cleanup-test',null);
        raise exception 'unexpected access';
    exception when insufficient_privilege then null; end;
    insert into delegation.cleanup_operators values(1,staff);
    insert into faculty.groups(edition,contact) values('cleanup-test','{"email":"faculty@example.test"}') returning id into institution;
    insert into faculty.requests(edition,group_id,kind,roster,roster_members,unit_amount,consent,receipt_path,idempotency_key,fingerprint,manual_actor)
    values('cleanup-test',institution,'initial',array['Persona Uno'],'[{"firstName":"Persona","lastName":"Uno"}]',
        10000,true,'test/1',gen_random_uuid(),'test',staff);
    assert (select count(*)=1 from mail.jobs where kind='faculty');
    preview:=public.registration_cleanup_preview();
    insert into delegation.submissions(edition,idempotency_key,fingerprint,payload,waitlisted,payment_status)
    values ('cleanup-test',gen_random_uuid(),'test','{"participants":[{"email":"a@example.test"}]}',false,'approved');
    begin
        perform public.clear_registrations('BORRAR cleanup-test',preview);
        raise exception 'stale preview';
    exception when raise_exception then assert sqlerrm='cleanup_blocked'; end;
    preview:=public.registration_cleanup_preview();
    update faculty.editions set is_open=true;
    begin
        perform public.clear_registrations('BORRAR cleanup-test',preview);
        raise exception 'open edition';
    exception when raise_exception then assert sqlerrm='cleanup_blocked'; end;
    update faculty.editions set is_open=false;
    perform public.clear_registrations('BORRAR cleanup-test',preview);
    assert not exists(select from delegation.submissions);
    assert not exists(select from faculty.groups);
    assert not exists(select from mail.jobs);
    assert exists(select from mail.settings);
    assert exists(select from delegation.cleanup_operators);
    assert exists(select from delegation.panel_audit where operation='registration_cleanup');
    assert (select count(*) from catalog.representations)=catalog_before;
end $$;
rollback;
