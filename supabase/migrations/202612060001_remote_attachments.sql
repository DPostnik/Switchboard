-- Attachment v1. The Mac must recheck the project, chat and command before delivery.
begin;
insert into storage.buckets(id, name, public, file_size_limit)
values ('remote-attachments', 'remote-attachments', false, 4194304);

create table public.remote_attachments (
    id uuid primary key,
    owner uuid not null default auth.uid(),
    device uuid not null,
    project text not null,
    chat text not null check (length(chat) between 1 and 500),
    command_id uuid not null,
    ordinal smallint not null check (ordinal between 0 and 63),
    direction text not null check (direction in ('upload','download')),
    media_type text not null check (media_type in ('audio/aac','audio/mp4','audio/mpeg','image/png','image/jpeg','image/webp')),
    byte_count bigint not null check (byte_count between 1 and 1073741824),
    sha256 text not null check (sha256 ~ '^[0-9a-f]{64}$'),
    state text not null default 'uploading' check (state in ('uploading','ready','received','failed')),
    expires_at timestamptz not null default (now() + interval '24 hours'),
    foreign key (device, owner) references public.remote_devices(id, owner) on delete cascade,
    unique (owner, device, command_id, direction, ordinal)
);
create index remote_attachment_deadline on public.remote_attachments(expires_at);
alter table public.remote_attachments enable row level security;
revoke all on public.remote_attachments from public, anon, authenticated;
grant select, insert(id,device,project,chat,command_id,ordinal,direction,media_type,byte_count,sha256),
      update(state) on public.remote_attachments to authenticated;
create policy attachment_select on public.remote_attachments for select to authenticated
using (owner = (select auth.uid()));
create policy attachment_insert on public.remote_attachments for insert to authenticated
with check (owner = (select auth.uid()) and exists (
    select from public.remote_devices d where d.id = device and d.owner = auth.uid() and project = any(d.projects)
));
create policy attachment_update on public.remote_attachments for update to authenticated
using (owner = (select auth.uid()) and expires_at > now()) with check (owner = (select auth.uid()));

-- Opaque object paths are attachment UUID/zero-based chunk number. The separate
-- 'name' object contains only the original basename, removed with the payload.
create policy attachment_object_insert on storage.objects for insert to authenticated
with check (bucket_id = 'remote-attachments' and exists (
    select from public.remote_attachments a where a.id::text = split_part(name,'/',1)
    and a.expires_at > now() and a.state = 'uploading'
    and (name = a.id::text || '/name' or
        (name ~ '^[0-9a-f-]{36}/(0|[1-9][0-9]{0,2})$' and
        case when split_part(name,'/',2) ~ '^[0-9]{1,3}$' then split_part(name,'/',2)::int end
            < (a.byte_count + 4194303) / 4194304))
));
create policy attachment_object_read on storage.objects for select to authenticated
using (bucket_id = 'remote-attachments' and exists (
    select from public.remote_attachments a where a.id::text = split_part(name,'/',1)
    and a.expires_at > now() and a.state in ('uploading','ready')
));
create policy attachment_object_delete on storage.objects for delete to authenticated
using (bucket_id = 'remote-attachments' and exists (
    select from public.remote_attachments a where a.id::text = split_part(name,'/',1)
));

create function public.guard_attachment_state() returns trigger
language plpgsql set search_path = '' as $$
begin
    if old.state = 'uploading' and new.state = 'ready' then
        if exists (
            select from generate_series(0, ((new.byte_count-1)/4194304)::int) chunk
            where not exists (select from storage.objects o where o.bucket_id = 'remote-attachments'
                and o.name = new.id::text || '/' || chunk::text
                and (o.metadata->>'size')::bigint = least(4194304, new.byte_count - chunk::bigint * 4194304))
        ) or not exists (select from storage.objects o where o.bucket_id = 'remote-attachments'
            and o.name = new.id::text || '/name' and (o.metadata->>'size')::bigint between 1 and 255) then
            raise exception 'attachment incomplete';
        end if;
    elsif not ((old.state = 'ready' and new.state = 'received')
           or (old.state in ('uploading','ready') and new.state = 'failed')) then
        raise exception 'invalid attachment transition';
    end if;
    return new;
end $$;
create trigger attachment_state before update of state on public.remote_attachments
for each row execute function public.guard_attachment_state();

notify pgrst, 'reload schema';
commit;
