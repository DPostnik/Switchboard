-- A client allocates the command UUID first, uploads and finalizes each file,
-- then submits the immutable command. An old client omits the new column.
begin;
alter table public.remote_commands add column attachment_ids uuid[];
create function public.check_remote_attachment_command() returns trigger
language plpgsql set search_path = '' as $$
begin
    if new.attachment_ids is null then return new; end if;
    if new.kind not in ('send','create','queue','interrupt')
       or array_ndims(new.attachment_ids) is distinct from 1
       or cardinality(new.attachment_ids) not between 1 and 4
       or exists (
          select from unnest(new.attachment_ids) with ordinality item(id, position)
          where not exists (select from public.remote_attachments a
            where a.id = item.id and a.owner = new.owner and a.device = new.device
              and a.project = new.project and a.chat = new.chat and a.command_id = new.id
              and a.ordinal = item.position - 1 and a.direction = 'upload'
              and a.state = 'ready' and a.expires_at > now()))
    then raise exception 'invalid attachment binding'; end if;
    return new;
end $$;
create trigger remote_command_attachments before insert on public.remote_commands
for each row execute function public.check_remote_attachment_command();
notify pgrst, 'reload schema';
commit;
