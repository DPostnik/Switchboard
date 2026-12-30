-- Clients may upload any file to the Mac as 'application/octet-stream', up to 128 MB. Apply after remote_video.
-- Until this is applied, `remote_attachment_version` stays 1 and clients offer only the audio and image types.
begin;
alter table public.remote_attachments drop constraint if exists remote_attachments_media_type_check;
alter table public.remote_attachments add constraint remote_attachments_media_type_check check (
    media_type in ('audio/aac','audio/mp4','audio/mpeg','image/png','image/jpeg','image/webp')
    or (direction = 'download' and media_type in ('video/mp4','video/quicktime','video/webm') and byte_count <= 41943040)
    or (direction = 'upload' and media_type = 'application/octet-stream' and byte_count <= 134217728)
);
create or replace function public.remote_attachment_version() returns integer
language sql stable set search_path = '' as $$ select 2 $$;
revoke all on function public.remote_attachment_version() from public, anon;
grant execute on function public.remote_attachment_version() to authenticated;
notify pgrst, 'reload schema';
commit;
