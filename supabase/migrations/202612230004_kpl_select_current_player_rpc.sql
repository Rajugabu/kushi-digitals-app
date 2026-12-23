-- Restore the admin RPC used by the KPL player selector.
-- This migration changes no auction rows, bids, team purses, or sale history.
do $migration$
begin
  if not exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'kpl_auction_state'
      and column_name in ('id', 'current_player_id', 'current_round', 'updated_at')
    group by table_name
    having count(*) = 4
  ) or not exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'kpl_players'
      and column_name in (
        'id', 'player_name', 'status', 'sold_team_id', 'sold_price',
        'last_auction_round', 'updated_at'
      )
    group by table_name
    having count(*) = 7
  ) or not exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'kpl_bids'
      and column_name in ('player_id', 'created_at')
    group by table_name
    having count(*) = 2
  ) then
    raise exception 'KPL auction-round migrations are required before installing kpl_select_current_player';
  end if;
end;
$migration$;

create or replace function public.kpl_select_current_player(p_player_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_player public.kpl_players%rowtype;
  v_previous public.kpl_players%rowtype;
  v_now timestamptz := clock_timestamp();
begin
  if not exists (
    select 1
    from public.kpl_admins
    where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can select players'
      using errcode = '42501';
  end if;

  select *
  into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found then
    raise exception 'Auction state not found';
  end if;

  select *
  into v_player
  from public.kpl_players
  where id = p_player_id
  for update;
  if not found then
    raise exception 'Player not found';
  end if;

  if v_player.status = 'sold'
    or v_player.sold_team_id is not null
    or v_player.sold_price is not null
    or exists (
      select 1
      from public.kpl_players sold
      where sold.id <> p_player_id
        and sold.status = 'sold'
        and lower(btrim(sold.player_name)) = lower(btrim(v_player.player_name))
        and btrim(v_player.player_name) <> ''
    ) then
    raise exception 'A player with a confirmed sale cannot be selected';
  end if;

  if v_player.status = 'live' and v_state.current_player_id = p_player_id then
    return;
  end if;

  if v_player.status not in ('pending', 'unsold')
    or v_player.last_auction_round >= v_state.current_round
    or (v_state.current_round = 1 and v_player.status = 'unsold') then
    raise exception 'Choose a player eligible in the current auction round';
  end if;

  if v_state.current_player_id is not null
    and v_state.current_player_id <> p_player_id then
    select *
    into v_previous
    from public.kpl_players
    where id = v_state.current_player_id
    for update;

    if found
      and v_previous.status = 'live'
      and v_previous.sold_team_id is null
      and v_previous.sold_price is null then
      if exists (
        select 1
        from public.kpl_bids bid
        where bid.player_id = v_previous.id
          and (
            v_previous.updated_at is null
            or bid.created_at >= v_previous.updated_at
          )
      ) then
        raise exception 'The current player has bids; finalize or resolve that player before changing selection';
      end if;

      update public.kpl_players
      set status = 'pending',
          last_auction_round = v_state.current_round,
          updated_at = v_now
      where id = v_previous.id;
    end if;
  end if;

  update public.kpl_players
  set status = 'live',
      updated_at = v_now
  where id = p_player_id
    and status in ('pending', 'unsold')
    and last_auction_round < v_state.current_round
    and (v_state.current_round > 1 or status = 'pending')
    and sold_team_id is null
    and sold_price is null;
  if not found then
    raise exception 'Player changed before selection completed; refresh and retry';
  end if;

  update public.kpl_auction_state
  set current_player_id = p_player_id,
      updated_at = v_now
  where id = true;
end;
$function$;

revoke all on function public.kpl_select_current_player(uuid) from public, anon;
grant execute on function public.kpl_select_current_player(uuid) to authenticated;

notify pgrst, 'reload schema';
