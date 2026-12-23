-- Overview on the web, two additive parts behind one version gate:
-- 1. control: a generic command kind for app actions, so a new action needs no migration.
-- 2. The project list travels only when it changed, in both directions.
-- Older clients keep working: they send and read the whole project list as before, and older Macs reject `control`
-- as an unknown command. Apply after remote_web_push.
begin;

-- text holds {"action": "...", ...}. The Mac decides which actions exist and rejects the rest.
create function public.valid_remote_control(value text) returns boolean
language plpgsql immutable set search_path = '' as $$
declare document jsonb;
begin
    if octet_length(value) > 65536 then return false; end if;
    document := value::jsonb;
    return coalesce(jsonb_typeof(document) = 'object' and jsonb_typeof(document->'action') = 'string'
                    and document->>'action' ~ '^[a-z][a-z0-9_]{0,39}$', false);
exception when others then return false;
end $$;
alter table public.remote_commands drop constraint remote_commands_kind_check;
alter table public.remote_commands add constraint remote_commands_kind_check
    check (kind in ('send','stop','allow','deny','create','configure','file','answer','queue','interrupt','restore','search','restart','control'));
-- Attachments are already limited to message kinds by the check_remote_attachment_command trigger.
alter table public.remote_commands add constraint remote_control_valid check (
    kind <> 'control' or (approval is null and turn is null and photos is null and settings is null and answers is null
        and public.valid_remote_control(text))
);

-- The device revision at which its project list last changed. The trigger owns the value; clients cannot set it.
lock table public.remote_devices in share row exclusive mode;
alter table public.remote_devices add column projects_revision bigint not null default 0;
-- Before the trigger changes: a client that last read an older revision must still get the current list.
update public.remote_devices set projects_revision = revision;
create or replace function public.remote_snapshot_revision() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
    if tg_op = 'INSERT' then
        new.revision := nextval('public.remote_snapshot_revisions');
        new.projects_revision := new.revision;
    elsif new.snapshot is distinct from old.snapshot then
        new.revision := nextval('public.remote_snapshot_revisions');
        new.projects_revision := case when new.snapshot->'projects' is distinct from old.snapshot->'projects'
                                      then new.revision else old.projects_revision end;
    else
        new.revision := old.revision;
        new.projects_revision := old.projects_revision;
    end if;
    return new;
end $$;

-- Same signature. A null project_list keeps the stored one; the Mac sends null when the list did not change.
create or replace function public.patch_remote_snapshot(device_id uuid, device_name text, project_list jsonb,
                                                        chat_order text[], changed_chats jsonb) returns void
language plpgsql security invoker set search_path = '' as $$
declare previous jsonb; document jsonb; listed jsonb;
begin
    if auth.uid() is null or jsonb_array_length(changed_chats) > 60 or cardinality(chat_order) > 60 then
        raise exception 'invalid snapshot';
    end if;
    select snapshot into previous from public.remote_devices where id = device_id for update;
    listed := coalesce(nullif(project_list, 'null'::jsonb), previous->'projects');
    if listed is null then raise exception 'invalid snapshot'; end if;
    select jsonb_build_object('version',1,'projects',listed,'chats',coalesce(jsonb_agg(c.payload order by ids.ord),'[]'::jsonb))
    into document from unnest(chat_order) with ordinality ids(id,ord)
    cross join lateral (
        select payload from (
            select value as payload, 0 as priority from jsonb_array_elements(changed_chats) where value->>'id' = ids.id
            union all
            select value, 1 from jsonb_array_elements(coalesce(previous->'chats','[]'::jsonb)) where value->>'id' = ids.id
        ) matches order by priority limit 1
    ) c;
    insert into public.remote_devices(id,owner,name,projects,snapshot)
    values(device_id,auth.uid(),device_name,array(select value->>'id' from jsonb_array_elements(listed)),document)
    on conflict(id) do update set name = excluded.name, projects = excluded.projects,
        snapshot = excluded.snapshot, seen = now();
end $$;

-- read_remote_changes stays as it is for older clients. This one leaves `projects` out of the snapshot when the
-- caller's revision already has the current list.
create function public.read_remote_updates(device_id uuid, since_revision bigint) returns jsonb
language sql stable security invoker set search_path = '' as $$
    select case when d.projects_revision <= since_revision
                then public.read_remote_changes(device_id, since_revision) #- '{device,snapshot,projects}'
                else public.read_remote_changes(device_id, since_revision) end
    from public.remote_devices d where d.id = device_id;
$$;
create function public.remote_overview_version() returns integer
language sql stable security invoker set search_path = '' as $$ select 1; $$;
revoke all on function public.read_remote_updates(uuid,bigint), public.remote_overview_version() from public;
grant execute on function public.read_remote_updates(uuid,bigint), public.remote_overview_version() to authenticated;
notify pgrst, 'reload schema';
commit;
