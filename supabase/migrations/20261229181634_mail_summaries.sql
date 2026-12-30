-- Deploy the worker supporting finance before enabling the internal address.
alter table mail.settings add column finance_recipient text;
alter table mail.jobs drop constraint jobs_kind_check,
    add constraint jobs_kind_check check (kind in ('registration','assignment','faculty','finance','approval','resend'));
create unique index mail_finance_payment on mail.jobs(payment) where kind='finance';

create function mail.notify_finance() returns trigger language plpgsql set search_path='' as $$
begin
    insert into mail.jobs(edition,mode,kind,payment,group_id,recipient)
    select new.edition,new.mode,'finance',new.payment,new.group_id,m.finance_recipient
    from mail.settings m where m.edition=new.edition and m.mode=new.mode and m.finance_recipient is not null
    on conflict (payment) where kind='finance' do nothing;
    return null;
end $$;
revoke all on function mail.notify_finance() from public,anon,authenticated,service_role;
create trigger notify_finance after insert on mail.jobs
    for each row when (new.kind='faculty') execute function mail.notify_finance();

-- Preserve the original validity checks and code decryption for existing kinds.
alter function mail.payload(mail.jobs) rename to base_payload;
create function mail.payload(j mail.jobs) returns jsonb language plpgsql set search_path='' as $$
declare
    content jsonb;
    summary jsonb;
begin
    if j.kind='finance' then
        return (select jsonb_build_object('folio',g.folio,'institution',g.contact->>'institution',
            'operation',r.kind,'people',r.people,'payment',r.id)
            from faculty.groups g join faculty.requests r on r.group_id=g.id
            join mail.settings m on m.edition=g.edition and m.mode=j.mode
            where g.id=j.group_id and g.edition=j.edition and g.cancelled_at is null
              and r.id=j.payment and r.payment_status='in_review' and m.finance_recipient=j.recipient);
    end if;
    content:=mail.base_payload(j);
    if content is null or j.kind='assignment' then return content; end if;
    if j.kind='registration' then
        select jsonb_build_object(
            'participants',(select jsonb_agg(jsonb_build_object(
                'name',concat_ws(' ',p->>'firstName',p->>'lastName'),'school',p->>'school',
                'level',p->>'level') order by n)
                from jsonb_array_elements(s.payload->'participants') with ordinality a(p,n)),
            'preferences',coalesce((select jsonb_agg(jsonb_build_object('committee',c->>'committee',
                'options',array(select r.representation_name
                    from jsonb_array_elements_text(c->'ids') with ordinality b(key,priority)
                    join catalog.representations r on r.edition=s.edition and r.id=key::uuid
                    order by priority)) order by n)
                from jsonb_array_elements(s.payload->'preferences') with ordinality a(c,n)),'[]'::jsonb),
            'official',exists(select from delegation.official_codes o where o.submission=s.internal_number),
            'institution',(select g.contact->>'institution' from delegation.official_codes o
                join faculty.groups g on g.id=o.official_delegation and g.edition=s.edition
                where o.submission=s.internal_number limit 1))
        into summary from delegation.submissions s where s.internal_number=j.submission
          and exists(select from jsonb_array_elements(s.payload->'participants') p
              where lower(trim(p->>'email'))=lower(trim(j.recipient)));
    else
        select jsonb_build_object('institution',g.contact->>'institution',
            'contactName',concat_ws(' ',g.contact->>'firstName',g.contact->>'lastName'),
            'position',g.contact->>'position')
        into summary from faculty.groups g where g.id=j.group_id;
    end if;
    return content || summary;
end $$;
revoke all on function mail.payload(mail.jobs) from public,anon,authenticated,service_role;
