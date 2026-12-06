begin;
alter table public.remote_web_messages drop constraint remote_web_images_bounded;
alter table public.remote_web_messages add constraint remote_web_images_bounded check (
    images is null or (jsonb_typeof(images) = 'array' and jsonb_array_length(images) <= 16 and octet_length(images::text) <= 530000)
);
create policy attachment_download_command on public.remote_attachments as restrictive for insert to authenticated
with check (direction <> 'download' or exists (select from public.remote_commands c
    where c.id = command_id and c.owner = auth.uid() and c.device = remote_attachments.device
    and c.project = remote_attachments.project and c.chat = remote_attachments.chat
    and c.kind = 'file' and c.text like 'original:%' and c.status = 'claimed'));
alter table public.remote_commands drop constraint remote_settings_valid;
alter table public.remote_commands add constraint remote_settings_valid check (
    public.valid_remote_settings(settings, kind)
    and (kind not in ('create','configure') or (approval is null and turn is null))
    and (kind <> 'create' or (chat in ('mobile:' || id::text, 'web:' || id::text)
                              and (coalesce(cardinality(attachment_ids),0) > 0 or length(trim(text)) > 0 or coalesce(jsonb_array_length(photos),0) > 0)))
    and (kind <> 'configure' or (text = '' and photos is null))
);
alter table public.remote_commands drop constraint remote_working_send_valid;
alter table public.remote_commands add constraint remote_working_send_valid check (
    kind not in ('queue','interrupt') or (approval is null and settings is null
        and (coalesce(cardinality(attachment_ids),0) > 0 or length(trim(text)) > 0 or coalesce(jsonb_array_length(photos), 0) > 0)
        and (kind <> 'interrupt' or (turn is not null and length(turn) between 1 and 500)))
);
notify pgrst, 'reload schema';
commit;
