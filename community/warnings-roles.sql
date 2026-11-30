-- Additive Community warning history and warn_members role permission.
-- Run after setup.sql and the existing upgrade.sql. This preserves existing rows.
begin;

create table if not exists public.community_member_warnings (
  id uuid primary key default gen_random_uuid(),
  server_id uuid not null references public.community_servers(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  issued_by uuid references auth.users(id) on delete set null,
  reason text not null check (char_length(reason) between 3 and 500),
  created_at timestamptz not null default now(),
  dismissed_at timestamptz,
  dismissed_by uuid references auth.users(id) on delete set null
);
create index if not exists community_member_warnings_lookup
  on public.community_member_warnings(server_id,user_id,created_at desc);

create table if not exists public.community_member_timeouts (
  id uuid primary key default gen_random_uuid(),
  server_id uuid not null references public.community_servers(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  set_by uuid references auth.users(id) on delete set null,
  reason text not null check (char_length(reason) between 3 and 300),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  revoked_at timestamptz,
  revoked_by uuid references auth.users(id) on delete set null
);
create index if not exists community_member_timeouts_lookup
  on public.community_member_timeouts(server_id,user_id,expires_at desc);

create or replace function public.community_has_permission(s uuid,p text) returns boolean
language sql stable security definer set search_path='' as $$
 select exists(
  select 1
  from public.community_server_members m
  left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
  where m.server_id=s and m.user_id=(select auth.uid()) and (
   m.role='owner'
   or (m.role='moderator' and p=any(array['manage_channels','create_invite','manage_members','manage_messages','pin_messages','warn_members']))
   or coalesce((r.permissions->>p)::boolean,false)
  )
 );
$$;

create or replace function public.upsert_community_role(s uuid,rid uuid,n text,c text,pos integer,perms jsonb) returns uuid
language plpgsql security definer set search_path='' as $$
declare result_id uuid; key text;
begin
 if not public.has_server_role(s,array['owner']) then raise exception 'Only the server owner can manage roles.'; end if;
 if char_length(btrim(n)) not between 2 and 24 or c !~ '^#[0-9a-fA-F]{6}$' or pos not between 1 and 999 or jsonb_typeof(perms)<>'object' then raise exception 'Role settings are invalid.'; end if;
 for key in select jsonb_object_keys(perms) loop
  if key not in ('manage_channels','create_invite','manage_members','manage_messages','pin_messages','warn_members') then raise exception 'Unknown permission.'; end if;
  if jsonb_typeof(perms->key)<>'boolean' then raise exception 'Permissions must be on or off.'; end if;
 end loop;
 if rid is null then
  insert into public.community_server_roles(server_id,name,color,position,permissions) values(s,btrim(n),c,pos,perms) returning id into result_id;
 else
  update public.community_server_roles set name=btrim(n),color=c,position=pos,permissions=perms where id=rid and server_id=s returning id into result_id;
  if result_id is null then raise exception 'Role not found in this server.'; end if;
 end if;
 return result_id;
end;
$$;

create or replace function public.issue_community_warning(s uuid,u uuid,reason text) returns uuid
language plpgsql security definer set search_path='' as $$
declare actor_rank integer; target_rank integer; warning_id uuid; clean_reason text:=btrim(regexp_replace(reason,'\s+',' ','g'));
begin
 if not public.community_has_permission(s,'warn_members') then raise exception 'You do not have permission to warn members.'; end if;
 if char_length(clean_reason) not between 3 and 500 then raise exception 'Enter a warning reason between 3 and 500 characters.'; end if;
 select case when m.role='owner' then 10000 when m.role='moderator' then 1000 else coalesce(r.position,0) end
 into actor_rank from public.community_server_members m
 left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
 where m.server_id=s and m.user_id=(select auth.uid());
 select case when m.role='owner' then 10000 when m.role='moderator' then 1000 else coalesce(r.position,0) end
 into target_rank from public.community_server_members m
 left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
 where m.server_id=s and m.user_id=u;
 if target_rank is null or u=(select auth.uid()) or target_rank>=actor_rank then
  raise exception 'You can only warn another member with a lower role than yours.';
 end if;
 insert into public.community_member_warnings(server_id,user_id,issued_by,reason)
 values(s,u,(select auth.uid()),clean_reason) returning id into warning_id;
 return warning_id;
end;
$$;

create or replace function public.dismiss_community_warning(s uuid,w uuid) returns void
language plpgsql security definer set search_path='' as $$
declare target_user uuid; actor_rank integer; target_rank integer;
begin
 if not public.community_has_permission(s,'warn_members') then raise exception 'You do not have permission to resolve warnings.'; end if;
 select user_id into target_user from public.community_member_warnings where id=w and server_id=s and dismissed_at is null;
 if target_user is null then raise exception 'Warning not found or already resolved.'; end if;
 select case when m.role='owner' then 10000 when m.role='moderator' then 1000 else coalesce(r.position,0) end
 into actor_rank from public.community_server_members m
 left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
 where m.server_id=s and m.user_id=(select auth.uid());
 select case when m.role='owner' then 10000 when m.role='moderator' then 1000 else coalesce(r.position,0) end
 into target_rank from public.community_server_members m
 left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
 where m.server_id=s and m.user_id=target_user;
 if target_rank is null or target_rank>=actor_rank then raise exception 'You can only resolve warnings for a member with a lower role.'; end if;
 update public.community_member_warnings set dismissed_at=now(),dismissed_by=(select auth.uid())
 where id=w and server_id=s and dismissed_at is null;
 if not found then raise exception 'Warning was already resolved.'; end if;
end;
$$;

create or replace function public.is_community_timed_out(s uuid,u uuid) returns boolean
language sql stable security definer set search_path='' as $$
 select case when u=(select auth.uid()) or public.community_has_permission(s,'warn_members')
   then exists(select 1 from public.community_member_timeouts t
     where t.server_id=s and t.user_id=u and t.revoked_at is null and t.expires_at>now())
   else false end;
$$;

create or replace function public.set_community_timeout(s uuid,u uuid,minutes integer,reason text) returns uuid
language plpgsql security definer set search_path='' as $$
declare actor_rank integer; target_rank integer; timeout_id uuid; clean_reason text:=btrim(regexp_replace(reason,'\s+',' ','g'));
begin
 if not public.community_has_permission(s,'warn_members') then raise exception 'You do not have permission to timeout members.'; end if;
 if minutes is null or minutes not in (1,5,10,30,60,1440) then raise exception 'Choose a timeout duration from the available options.'; end if;
 if char_length(clean_reason) not between 3 and 300 then raise exception 'Enter a timeout reason between 3 and 300 characters.'; end if;
 select case when m.role='owner' then 10000 when m.role='moderator' then 1000 else coalesce(r.position,0) end
 into actor_rank from public.community_server_members m
 left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
 where m.server_id=s and m.user_id=(select auth.uid());
 select case when m.role='owner' then 10000 when m.role='moderator' then 1000 else coalesce(r.position,0) end
 into target_rank from public.community_server_members m
 left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
 where m.server_id=s and m.user_id=u;
 if target_rank is null or u=(select auth.uid()) or target_rank>=actor_rank then
  raise exception 'You can only timeout another member with a lower role than yours.';
 end if;
 update public.community_member_timeouts set revoked_at=now(),revoked_by=(select auth.uid())
 where server_id=s and user_id=u and revoked_at is null and expires_at>now();
 insert into public.community_member_timeouts(server_id,user_id,set_by,reason,expires_at)
 values(s,u,(select auth.uid()),clean_reason,now()+make_interval(mins=>minutes)) returning id into timeout_id;
 return timeout_id;
end;
$$;

create or replace function public.clear_community_timeout(s uuid,t uuid) returns void
language plpgsql security definer set search_path='' as $$
declare target_user uuid; actor_rank integer; target_rank integer;
begin
 if not public.community_has_permission(s,'warn_members') then raise exception 'You do not have permission to clear timeouts.'; end if;
 select user_id into target_user from public.community_member_timeouts
 where id=t and server_id=s and revoked_at is null and expires_at>now();
 if target_user is null then raise exception 'Active timeout not found.'; end if;
 select case when m.role='owner' then 10000 when m.role='moderator' then 1000 else coalesce(r.position,0) end
 into actor_rank from public.community_server_members m
 left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
 where m.server_id=s and m.user_id=(select auth.uid());
 select case when m.role='owner' then 10000 when m.role='moderator' then 1000 else coalesce(r.position,0) end
 into target_rank from public.community_server_members m
 left join public.community_server_roles r on r.id=m.custom_role_id and r.server_id=m.server_id
 where m.server_id=s and m.user_id=target_user;
 if target_rank is null or target_rank>=actor_rank then raise exception 'You can only clear a timeout for a member with a lower role.'; end if;
 update public.community_member_timeouts set revoked_at=now(),revoked_by=(select auth.uid())
 where id=t and server_id=s and revoked_at is null and expires_at>now();
 if not found then raise exception 'Timeout already expired or cleared.'; end if;
end;
$$;

alter table public.community_member_warnings enable row level security;
drop policy if exists "Members read own warnings and staff read server warnings" on public.community_member_warnings;
create policy "Members read own warnings and staff read server warnings"
 on public.community_member_warnings for select to authenticated
 using ((select public.is_server_member(server_id)) and
        (user_id=(select auth.uid()) or (select public.community_has_permission(server_id,'warn_members'))));

alter table public.community_member_timeouts enable row level security;
drop policy if exists "Members read own timeouts and staff read server timeouts" on public.community_member_timeouts;
create policy "Members read own timeouts and staff read server timeouts"
 on public.community_member_timeouts for select to authenticated
 using ((select public.is_server_member(server_id)) and
        (user_id=(select auth.uid()) or (select public.community_has_permission(server_id,'warn_members'))));

drop policy if exists "Members post as themselves unless timed out" on public.community_server_messages;
drop policy if exists "Members post as themselves" on public.community_server_messages;
create policy "Members post as themselves" on public.community_server_messages for insert to authenticated with check(
 user_id=(select auth.uid()) and (select public.is_server_member(server_id))
 and (select public.server_channel_matches(channel_id,server_id))
 and (select public.server_member_name_matches(server_id,user_id,author))
 and (reply_to is null or (select public.community_reply_matches(reply_to,channel_id,server_id)))
 and (attachment_path='' or (split_part(attachment_path,'/',1)=server_id::text and split_part(attachment_path,'/',2)=user_id::text))
 and not (select public.is_community_timed_out(server_id,user_id))
);

revoke all on public.community_member_warnings from anon,authenticated;
grant select on public.community_member_warnings to authenticated;
revoke all on public.community_member_timeouts from anon,authenticated;
grant select on public.community_member_timeouts to authenticated;
revoke execute on function public.issue_community_warning(uuid,uuid,text),public.dismiss_community_warning(uuid,uuid),public.set_community_timeout(uuid,uuid,integer,text),public.clear_community_timeout(uuid,uuid),public.is_community_timed_out(uuid,uuid) from public,anon;
grant execute on function public.issue_community_warning(uuid,uuid,text),public.dismiss_community_warning(uuid,uuid),public.set_community_timeout(uuid,uuid,integer,text),public.clear_community_timeout(uuid,uuid),public.is_community_timed_out(uuid,uuid) to authenticated;
commit;
