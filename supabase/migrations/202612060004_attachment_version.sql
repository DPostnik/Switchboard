begin;
create function public.remote_attachment_version() returns integer
language sql stable set search_path = '' as $$ select 1 $$;
revoke all on function public.remote_attachment_version() from public, anon;
grant execute on function public.remote_attachment_version() to authenticated;
notify pgrst, 'reload schema';
commit;
