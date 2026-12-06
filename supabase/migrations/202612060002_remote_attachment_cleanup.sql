-- Provision project_url and a server-only Storage service JWT in Vault before
-- applying. Use a private, unversioned bucket. Removing storage.objects rows
-- directly would leave the payload on the storage backend.
begin;
create extension if not exists pg_cron;
create extension if not exists pg_net;
create function public.cleanup_remote_attachments() returns void
language plpgsql security invoker set search_path = '' as $$
declare endpoint text; credential text; object_name text;
begin
    select decrypted_secret into endpoint from vault.decrypted_secrets where name = 'project_url';
    select decrypted_secret into credential from vault.decrypted_secrets where name = 'attachment_cleanup_service_jwt';
    if endpoint is null or endpoint !~ '^https://[a-z0-9-]+[.]supabase[.]co/?$'
       or coalesce(length(credential),0) = 0 then
        raise exception 'attachment cleanup requires project_url and attachment_cleanup_service_jwt in Vault';
    end if;
    for object_name in
        select o.name from storage.objects o
        left join public.remote_attachments a on a.id::text = split_part(o.name,'/',1)
        where o.bucket_id = 'remote-attachments' and o.name ~ '^[0-9a-f-]{36}/([0-9]{1,3}|name)$'
          and (a.id is null or a.expires_at <= now() or a.state in ('received','failed'))
        order by o.created_at limit 512
    loop
        perform net.http_delete(url := rtrim(endpoint,'/') || '/storage/v1/object/remote-attachments/' || object_name,
            headers := jsonb_build_object('apikey', credential, 'Authorization', 'Bearer ' || credential));
    end loop;
    delete from public.remote_attachments a where a.expires_at < now() - interval '7 days'
        and not exists(select from storage.objects o where o.bucket_id = 'remote-attachments'
            and split_part(o.name,'/',1) = a.id::text);
end $$;
revoke all on function public.cleanup_remote_attachments() from public, anon, authenticated;
select public.cleanup_remote_attachments();
select cron.schedule('switchboard-attachment-cleanup','* * * * *','select public.cleanup_remote_attachments()');
commit;
