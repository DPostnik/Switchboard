-- Web Push notifications (VAPID + RFC 8291): owner-only VAPID public key and browser push subscriptions.
-- Notification text is never stored here; the Mac encrypts and sends directly to browser push endpoints.
begin;

create table public.remote_web_push_config (
    owner uuid primary key default auth.uid() references auth.users(id) on delete cascade,
    vapid_public_key text not null check (vapid_public_key ~ '^[A-Za-z0-9_-]{80,100}$'),
    updated timestamptz not null default now()
);
alter table public.remote_web_push_config enable row level security;
create policy remote_web_push_config_owner on public.remote_web_push_config for all to authenticated
    using (owner = (select auth.uid())) with check (owner = (select auth.uid()));
revoke all on public.remote_web_push_config from anon;
grant select, insert, update, delete on public.remote_web_push_config to authenticated;
comment on table public.remote_web_push_config is 'Owner-only VAPID public key published by the Mac so browsers can subscribe to Web Push.';

create table public.remote_web_push_subscriptions (
    id uuid primary key,                       -- browser installation ID kept in localStorage
    owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
    endpoint text not null check (endpoint ~ '^https://' and length(endpoint) between 20 and 2048),
    p256dh text not null check (p256dh ~ '^[A-Za-z0-9_-]{80,100}$'),
    auth text not null check (auth ~ '^[A-Za-z0-9_-]{20,40}$'),
    locale text not null check (locale in ('ru','en')),
    updated timestamptz not null default now()
);
create index remote_web_push_subscriptions_owner on public.remote_web_push_subscriptions(owner, updated desc);
alter table public.remote_web_push_subscriptions enable row level security;
create policy remote_web_push_subscriptions_owner on public.remote_web_push_subscriptions for all to authenticated
    using (owner = (select auth.uid())) with check (owner = (select auth.uid()));
revoke all on public.remote_web_push_subscriptions from anon;
grant select, insert, update, delete on public.remote_web_push_subscriptions to authenticated;
comment on table public.remote_web_push_subscriptions is 'Browser Web Push subscriptions (at most 16 per owner). Endpoints and public keys only, no notification text.';

create function public.upsert_remote_web_push_config(public_key text)
returns void language plpgsql security invoker set search_path = '' as $$
begin
    if auth.uid() is null then raise exception 'not authenticated'; end if;
    insert into public.remote_web_push_config(owner, vapid_public_key)
        values (auth.uid(), public_key)
    on conflict (owner) do update set vapid_public_key = excluded.vapid_public_key, updated = now();
end $$;
revoke all on function public.upsert_remote_web_push_config(text) from public, anon;
grant execute on function public.upsert_remote_web_push_config(text) to authenticated;

create function public.register_remote_web_push(subscription_id uuid, sub_endpoint text,
                                                sub_p256dh text, sub_auth text, language text)
returns void language plpgsql security invoker set search_path = '' as $$
begin
    if auth.uid() is null then raise exception 'not authenticated'; end if;
    delete from public.remote_web_push_subscriptions where owner = auth.uid() and endpoint = sub_endpoint and id <> subscription_id;
    insert into public.remote_web_push_subscriptions(id, owner, endpoint, p256dh, auth, locale)
        values (subscription_id, auth.uid(), sub_endpoint, sub_p256dh, sub_auth, language)
    on conflict (id) do update set endpoint = excluded.endpoint, p256dh = excluded.p256dh,
        auth = excluded.auth, locale = excluded.locale, updated = now();
    delete from public.remote_web_push_subscriptions where owner = auth.uid() and id in (
        select s.id from public.remote_web_push_subscriptions s where s.owner = auth.uid()
        order by s.updated desc, s.id offset 16);
end $$;
revoke all on function public.register_remote_web_push(uuid, text, text, text, text) from public, anon;
grant execute on function public.register_remote_web_push(uuid, text, text, text, text) to authenticated;

create function public.remote_web_push_version() returns integer
language sql stable security invoker set search_path = '' as $$ select 1; $$;
revoke all on function public.remote_web_push_version() from public;
grant execute on function public.remote_web_push_version() to authenticated;

notify pgrst, 'reload schema';
commit;
