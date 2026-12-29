-- The Mac may answer an 'original:' request with a video. Apply after remote_attachments and slide_originals.
-- Uploads from clients keep the audio and image types. Until this is applied, the Mac does not publish chat videos.
begin;
alter table public.remote_attachments drop constraint remote_attachments_media_type_check;
alter table public.remote_attachments add constraint remote_attachments_media_type_check check (
    media_type in ('audio/aac','audio/mp4','audio/mpeg','image/png','image/jpeg','image/webp')
    or (direction = 'download' and media_type in ('video/mp4','video/quicktime','video/webm') and byte_count <= 41943040)
);
create function public.remote_video_version() returns integer
language sql stable security invoker set search_path = '' as $$ select 1; $$;
revoke all on function public.remote_video_version() from public, anon;
grant execute on function public.remote_video_version() to authenticated;
notify pgrst, 'reload schema';
commit;
