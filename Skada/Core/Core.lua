local folder, ns = ...
local Skada = LibStub("AceAddon-3.0"):NewAddon(ns, folder, "AceEvent-3.0", "AceTimer-3.0", "AceBucket-3.0", "AceHook-3.0", "AceConsole-3.0", "AceComm-3.0", "LibCompat-1.0-Skada")
_G[folder] = ns

local ACD = LibStub("AceConfigDialog-3.0")
local ACR = LibStub("AceConfigRegistry-3.0")
local DBI = LibStub("LibDBIcon-1.0", true)

-- cache frequently used globals
local _G = _G
local next, pairs, type, tonumber, tostring, min, max, floor = next, pairs, type, tonumber, tostring, math.min, math.max, math.floor
local strmatch, format, gsub, strlower, strfind = strmatch, string.format, string.gsub, string.lower, string.find
local Private, GetCreatureId = ns.Private, Skada.GetCreatureId
local tsort, tremove, wipe, setmetatable = table.sort, Private.tremove, wipe, setmetatable
local TempTable, new, del, copy = Private.TempTable, Private.newTable, Private.delTable, Private.tCopy
local InCombatLockdown, IsGroupInCombat, IsGroupDead = InCombatLockdown, Skada.IsGroupInCombat, Skada.IsGroupDead
local UnitGUID, GameTooltip, ReloadUI = UnitGUID, GameTooltip, ReloadUI
local IsShiftKeyDown, IsControlKeyDown = IsShiftKeyDown, IsControlKeyDown
local SecondsToTime, time, GetTime = SecondsToTime, time, GetTime
local CombatLogClearEntries = CombatLogClearEntries
local IsInGroup, IsInRaid, IsInPvP = Skada.IsInGroup, Skada.IsInRaid, Skada.IsInPvP
local GetNumGroupMembers, CheckDuplicate = Skada.GetNumGroupMembers, Private.CheckDuplicate
local L, callbacks, O = Skada.Locale, Skada.callbacks, Skada.options.args
local P, G, _

local LDB = LibStub("LibDataBroker-1.1")
local dataobj = LDB:NewDataObject(folder, {
	label = folder,
	type = "data source",
	icon = Skada.logo,
	text = "n/a"
})

-- Keybindings
BINDING_HEADER_SKADA = folder
BINDING_NAME_SKADA_TOGGLE = L["Toggle Windows"]
BINDING_NAME_SKADA_SHOWHIDE = L["Show/Hide Windows"]
BINDING_NAME_SKADA_RESET = L["Reset"]
BINDING_NAME_SKADA_NEWSEGMENT = L["New Segment"]
BINDING_NAME_SKADA_NEWPHASE = L["New Phase"]
BINDING_NAME_SKADA_STOP = L["Stop"]

-- things we need
local userGUID = Skada.userGUID
local userName = Skada.userName
local userClass = Skada.userClass

-- available display types
local displays = ns.displays or {}
ns.displays = displays

-- displays that show totals
local display_with_totals = ns.display_with_totals or {}
ns.display_with_totals = display_with_totals

-- update & tick timers
local update_timer, tick_timer, toggle_timer, version_timer
local roster_timer, bossdefeat_timer
local check_version, convert_version
local check_for_join_and_leave

-- list of players, pets and vehicles
local guidToUnit = Private.guidToUnit
local guidToClass = Private.guidToClass
local guidToName = Private.guidToName
local guidToOwner = Private.guidToOwner
local vehicles = {}

-- targets table used when detecting boss fights.
local _targets = nil

-- creature ids whose death is still needed to end a multi-creature fight,
-- and whether the first of them to die is already enough.
local pending_kills, pending_any = nil, false
local function track_fight_kills(fight)
	pending_kills, pending_any = del(pending_kills), false

	local ids = fight and Skada.fight_to_boss and Skada.fight_to_boss[fight]
	if type(ids) ~= "table" then return end

	pending_kills, pending_any = new(), ids.any or false
	for i = 1, #ids do
		pending_kills[ids[i]] = true
	end
end

-- guids of fight_roster members that died in the current segment.
local roster_dead = nil

-- a fight with a random line-up (see fight_roster) is won once every pool
-- member the segment logged as an enemy has died. runs on deaths only, and
-- only for a pool member, so walking the actors costs a handful of passes.
local function roster_defeated(set, id, guid)
	local roster = Skada.fight_roster and Skada.fight_roster[set.mobname]
	if not roster or not roster[id] or not guid then return false end

	roster_dead = roster_dead or new()
	roster_dead[guid] = true

	local seen, alive = 0, 0
	for _, actor in pairs(set.actors or Skada.dummyTable) do
		if actor.enemy and actor.id and roster[GetCreatureId(actor.id)] then
			seen = seen + 1
			if not roster_dead[actor.id] then
				alive = alive + 1
			end
		end
	end

	Skada:LogDebug("boss", "%s died (%s), %d of %d in the line-up still standing",
		tostring(set.mobname), tostring(id), alive, seen)
	return seen > 0 and alive == 0
end

-- "36939, 37200 (any)" out of the ids still owed, for the debug log only.
local function pending_kills_str()
	if not pending_kills then return "no" end

	local list = TempTable()
	for id in pairs(pending_kills) do
		list[#list + 1] = tostring(id)
	end

	local out = format("%s%s", list:concat(", "), pending_any and " (any)" or "")
	list:free()
	return out
end

-- last time a group pet or guardian showed up in the combat log.
local pet_activity = nil

-- diagnostics: what the 1s combat tick saw while a segment was open, and how
-- long the group stayed out of combat between two segments.
local last_combat_end = nil
local tick_stats = {ticks = 0, lockdown = 0, group = 0, pets = 0, pets_only = 0, stale = 0, pet_friendly = 0}

-- diagnostics: the last pet event that refreshed pet_activity, so a segment
-- held open by pets alone says which pet, on whom and with what.
local pet_holder = {}
local pets_holding = nil -- true while the current run of pets-only ticks lasts

local function pet_holder_str()
	if not pet_holder.event then return "none" end
	return format("%s %s > %s (%s) %.1f s ago", tostring(pet_holder.event), tostring(pet_holder.src),
		tostring(pet_holder.dst), tostring(pet_holder.spell), GetTime() - (pet_holder.at or 0))
end

-- diagnostics: combat log events thrown away because the segment was stopped,
-- and how long it stayed that way. smart stop freezes a segment seconds after a
-- boss dies, and anything logged afterwards is lost with no trace at all.
local dropped_events, dropped_time, stopped_since = 0, 0, nil

local function stopped_seconds()
	return dropped_time + (stopped_since and (GetTime() - stopped_since) or 0)
end

-- the whole group has to stay out of combat this long before we call the fight
-- over. a single 1s sample is not enough: unit combat flags flicker between
-- trash packs and used to chop one pull into several segments.
local COMBAT_END_GRACE = 3
ns.COMBAT_END_GRACE = COMBAT_END_GRACE -- the default the options fall back on
local function combat_end_grace()
	return max(0, P.combatgrace or COMBAT_END_GRACE)
end

-- UnitAffectingCombat can stay stuck on a group member for minutes, which kept
-- segments running long after everything was dead. a quiet combat log outranks
-- the flag: nothing logged for this long, and us out of combat, means over.
-- the profile may raise it; ending before the grace has run makes no sense.
local COMBAT_IDLE_TIMEOUT = 10
ns.COMBAT_IDLE_TIMEOUT = COMBAT_IDLE_TIMEOUT
local function combat_idle_timeout()
	if P.stalecombat == false then return end
	return max(combat_end_grace(), P.stalecombattime or COMBAT_IDLE_TIMEOUT)
end

-- a segment frozen by smart stop collects nothing, yet it used to sit there
-- until the group left combat. a raid that walks into the next boss without
-- ever dropping combat had that whole fight thrown away: one ICC run lost
-- Festergut entirely, 54271 combat log events over 8.5 minutes. close the
-- frozen segment on a timer instead, so the next pull gets its own.
-- only automatic stops count; "/skada stop" must stay stopped until resumed.
local AUTOSTOP_CLOSE = 5
ns.AUTOSTOP_CLOSE = AUTOSTOP_CLOSE -- the default the options fall back on
local autostop_deadline = nil
local function autostop_close()
	return max(1, P.autostopclose or AUTOSTOP_CLOSE)
end

-- a trash pull that runs into a boss used to hand the boss its whole history:
-- across three raid nights a third of every boss segment was the trash before
-- the pull, which drags the fight length up and everyone's numbers down. once
-- the segment has been running on non-boss targets this long, give the boss a
-- segment of its own instead.
--
-- only a segment that already ruled a target out (gotboss == false) can split,
-- so a fight the group opens on the boss is never touched. an add that lands
-- the first hit before the boss does needs an entry in creature_to_boss, or it
-- opens the segment on its own and the boss then splits away from its own adds.
local BOSS_SPLIT_TIME = 30
ns.BOSS_SPLIT_TIME = BOSS_SPLIT_TIME
local function boss_split_time()
	if P.bosssplit == false then return end
	return max(5, P.bosssplittime or BOSS_SPLIT_TIME)
end

-- the 3.3.5 client can stop handing the combat log to addons altogether until
-- its entries are cleared or the UI is reloaded. one RS 25 run (2026-10-11)
-- saved Baltharus and Saviana as kills with no actor, no damage and no healing
-- at all: 91 and 105 s in combat without a single event. Skada._cleu counts
-- every event ParseCombatLog is handed, so us in combat with that counter
-- standing still means the log is dead, and clearing it is what brings it back.
-- this runs whether or not the Tweaks combat log fix is on.
local CLEU_QUIET_TIMEOUT = 5
ns.CLEU_QUIET_TIMEOUT = CLEU_QUIET_TIMEOUT
local cleu_seen, cleu_quiet_since = nil, nil
local cleu_kicks, cleu_kicked = 0, nil -- kicks this segment, and one still unanswered

local function check_combat_log(lockdown)
	local seen = Skada._cleu
	if seen ~= cleu_seen then
		if cleu_kicked then
			cleu_kicked = nil
			Skada:Debug("\124cffffbb00CombatLog\124r: Back")
			Skada:LogDebug("combat", "the combat log is back after %d kick(s)", cleu_kicks)
		end
		cleu_seen, cleu_quiet_since = seen, nil
		return
	elseif not lockdown then
		cleu_quiet_since = nil
		return
	end

	local now = GetTime()
	cleu_quiet_since = cleu_quiet_since or now
	if now - cleu_quiet_since < CLEU_QUIET_TIMEOUT then return end

	cleu_quiet_since = now -- one kick per timeout, for as long as it stays dead
	cleu_kicks, cleu_kicked = cleu_kicks + 1, true
	CombatLogClearEntries()
	Skada:Debug("\124cffffbb00CombatLog\124r: Cleared")
	Skada:LogDebug("combat", "no combat log event for %d s while in combat, cleared its entries (kick %d)",
		CLEU_QUIET_TIMEOUT, cleu_kicks)
end

local out_of_combat_since = nil

local function reset_tick_stats()
	tick_stats.ticks, tick_stats.lockdown, tick_stats.stale = 0, 0, 0
	tick_stats.group, tick_stats.pets, tick_stats.pets_only = 0, 0, 0
	tick_stats.pet_friendly = 0
	pet_holder.event, pet_holder.src, pet_holder.dst, pet_holder.spell, pet_holder.at = nil, nil, nil, nil, nil
	pets_holding = nil
	dropped_events, dropped_time, stopped_since = 0, 0, nil
	cleu_kicks, cleu_quiet_since = 0, nil
	out_of_combat_since, autostop_deadline = nil, nil
end

-- t: the combat log event that opened the segment, if one did.
local function log_segment_gap(how, t)
	if not Skada.debuglog_on then return end
	Skada:LogDebug("segment", "new segment via %s, %s s since the previous one ended", how,
		last_combat_end and format("%.1f", GetTime() - last_combat_end) or "?")
	if t then
		Skada:LogDebug("segment", "  opened by %s %s > %s (%s) amount=%s", tostring(t.event), tostring(t.srcName),
			tostring(t.dstName), tostring(t.spellname or t.spellid), tostring(t.amount))
	end
end

-- list of feeds & selected feed
local feeds, selected_feed = {}, nil

-- window prototype
local Window = ns.Window

-- lists of modules and windows
local windows = ns.windows or {}
ns.windows = windows
local modes = ns.modes or {}
ns.modes = modes

-- flags for party, instance and ovo
local was_in_party = nil

-- prototypes and references
local setPrototype = ns.setPrototype
local classcolors = ns.classcolors

-------------------------------------------------------------------------------
-- local functions.

local StartWatching = Private.StartWatching
local StopWatching = Private.StopWatching
local set_active, add_window_options
local set_window_child, set_window_mode_title
local restore_view, restore_window_view
local check_group, combat_end, combat_start

-- verifies a set
local function verify_set(mode, set)
	if not mode or not set then return end

	if mode.AddSetAttributes then
		mode:AddSetAttributes(set)
	end

	if mode.AddPlayerAttributes or mode.AddEnemyAttributes then
		local actors = set.actors
		if not actors then return end
		for _, actor in pairs(actors) do
			if actor.enemy and mode.AddEnemyAttributes then
				mode:AddEnemyAttributes(actor, set)
			elseif not actor.enemy and mode.AddPlayerAttributes then
				mode:AddPlayerAttributes(actor, set)
			end
		end
	end
end

local create_set
local delete_set
do
	-- recycle sets
	local recycle_bin = {}

	-- cleans a set before reusing or deleting
	local clear = Private.clearTable
	local function clean_set(set)
		if set then
			local actors = set.actors
			wipe(set)
			setmetatable(set, nil)
			if actors then
				for k, v in pairs(actors) do
					actors[k] = clear(v)
					setmetatable(v, nil)
				end
				set.actors = actors
			end
		end
		return set
	end

	-- creates a new set
	-- @param 	setname 	the segment name
	-- @param 	set 		the set to override/reuse
	function create_set(setname, set)
		if set then
			set = clean_set(set)
		else
			set = next(recycle_bin)
			if set then
				recycle_bin[set] = nil
			else
				set = {}
			end
		end

		-- add stuff.
		set.name = setname
		set.starttime = time()
		set.time = 0
		set.actors = wipe(set.actors or {})

		-- last alterations before returning.
		for i = 1, #modes do
			verify_set(modes[i], set)
		end

		callbacks:Fire("Skada_SetCreated", set)
		return setPrototype:Bind(set)
	end

	-- deletes a set
	function delete_set(set)
		if set then
			recycle_bin[clean_set(set)] = true
		end
		return nil
	end
end

-- prepares the given set name.
local function check_set_name(set)
	local setname = set.mobname or L["Unknown"]

	if set.phase then
		setname = format(L["%s - Phase %s"], setname, set.phase)
		set.phase = nil
	end

	if P.setnumber then
		-- remove old data
		if Skada.sets.version then
			Skada.sets.sets, Skada.sets.version = nil, nil
		end
		setname = CheckDuplicate(setname, Skada.sets, "name")
	end

	set.name = setname
	return setname -- return reference.
end

-- unpin the failed attempts kept for a boss we have now killed. matching is by
-- creature id, so a segment split off the same pull (trash named after the boss)
-- is left alone: it never carried a gotboss.
--
-- a fight with no fight_to_boss entry carries a bare true instead of an id, and
-- every such fight carries the same one, so there the name has to tell them
-- apart or killing one would unpin another's wipes.
local function release_failed_attempts(gotboss, mobname)
	local by_name = type(gotboss) ~= "number"
	if by_name and not mobname then return end

	local sets = Skada.sets
	for i = 1, #sets do
		local set = sets[i]
		if set and set.keep and not set.success and set.gotboss == gotboss
			and (not by_name or set.mobname == mobname) then
			set.keep = nil
			Skada:LogDebug("segment", "  unpinned the failed %s attempt saved as \"%s\" (time=%s), superseded by a kill",
				tostring(set.mobname), tostring(set.name), tostring(set.time))
		end
	end
end

-- the segment name is fixed by the first mob the combat log happens to name,
-- and in a raid that is often an ordinary mob out of the trash pack: four
-- different trash pulls of one night came back as "Spider", "Spider (2)" and
-- so on, telling nobody anything.
--
-- once the segment is over the mobs can be ranked instead, so the name goes to
-- the one the raid actually fought: most damage taken from the raid, falling
-- back to the damage it dealt. a mob that neither dealt nor took a hit is a
-- bystander and is never considered, which is exactly what a critter is. a
-- boss fight already carries the right name and is left alone.
local function rename_after_main_enemy(set)
	if set.gotboss or not set.actors then return end

	local best, best_score
	for name, actor in pairs(set.actors) do
		if actor.enemy then
			-- damage taken by the mob is what the raid did to it, and it ranks
			-- above the damage it dealt: the target the raid burned is the
			-- fight, not whatever hit hardest back.
			local taken = actor.damaged or 0
			local dealt = actor.damage or 0
			local score = (taken * 2) + dealt
			if score > 0 and (not best_score or score > best_score) then
				best, best_score = name, score
			end
		end
	end

	if best and best ~= set.mobname then
		Skada:LogDebug("segment", "  renamed \"%s\" to \"%s\", the mob the raid actually fought",
			tostring(set.mobname), tostring(best))
		set.mobname = best
	end
end

-- a boss segment worth pinning has to show an actual attempt behind it. a pet
-- that pulled the boss, or a boss that evaded at once, leaves a segment
-- carrying the boss name and next to nothing else, and alwayskeepbosses would
-- keep that for good.
--
-- the raid never entering combat is the tell both cases share, so that alone
-- decides it: what the players did, not why the fight started. the damage
-- floor is a second net for the run where one player got a hit in before the
-- boss reset. a kill is always a real attempt and skips the check outright.
local KILL_TAIL_GAP = 5
local function is_real_attempt(set)
	if set.success then return true end -- a kill is never junk

	local prev = Skada.sets[1]
	if prev and prev.success and prev.gotboss and prev.gotboss == set.gotboss
		and prev.endtime and set.starttime and set.starttime - prev.endtime <= KILL_TAIL_GAP then
		return false, format("opened %d s after the kill of %s", set.starttime - prev.endtime, tostring(prev.mobname))
	end

	-- the raid was in combat on no tick of the whole segment: only pets, or
	-- nobody at all, ever fought.
	if tick_stats.ticks > 0 and tick_stats.group == 0 then
		return false, "the raid never entered combat"
	end

	-- a pull that produced almost no damage never happened either. the floor
	-- is per second so a long fight is not judged by the same number as a
	-- short one, and it stays far under anything a real pull reaches.
	local damage = set.damage or 0
	local floor = (P.minattemptdps or 0) * max(1, set.time or 1)
	if floor > 0 and damage < floor then
		return false, format("damage %d is under %d", damage, floor)
	end

	return true
end

-- a window remembers a saved segment by its index in Skada.sets, and so does
-- the view it returns to after combat. both have to move whenever the array
-- shifts under them, and at that very moment: clean_sets trims right after an
-- insert and counts on the indices already being current. every window moves
-- on its own, so a child window is never moved twice through its parent.
local function shift_window_sets(index, delta)
	for i = 1, #windows do
		local win = windows[i]
		if win then
			local selected = tonumber(win.selectedset)
			if selected and selected >= index then
				win.selectedset = selected + delta
				win.changed = true
			end
			local restore = tonumber(win.restore_set)
			if restore and restore >= index then
				win.restore_set = restore + delta
			end
		end
	end
end

-- process the given set and stores into sv.
-- returns the set if it survived, nil if it was recycled.
local tinsert = table.insert
local function process_set(set, curtime, mobname)
	if not set then
		return delete_set(set) -- just in case
	end

	curtime = curtime or time()

	-- remove any additional keys.
	set.started, set.stopped, set.success_src = nil, nil, nil
	set.gotboss = set.gotboss or nil -- remove false

	if not P.onlykeepbosses or set.gotboss then
		set.mobname = mobname or set.mobname -- override name
		if set.mobname ~= nil and (P.inCombat or curtime - set.starttime >= (P.minsetlength or 5)) then
			set.endtime = set.endtime and set.endtime > set.starttime and set.endtime or curtime
			set.time = max(1, set.endtime - set.starttime)

			-- a phase set is handed its parent's name and must keep it
			if not mobname and P.trashrename then
				rename_after_main_enemy(set)
			end

			set.name = check_set_name(set)

			-- always keep boss fights. an aborted pull counts as one, so log
			-- what is being pinned: a 34s segment with no damage in it is kept
			-- for good and only the user can delete it again. a segment with no
			-- real attempt behind it is left unpinned instead, so the ordinary
			-- segment limit trims it away like any other.
			local real, why
			if set.gotboss and P.alwayskeepbosses then
				real, why = is_real_attempt(set)
			end

			if why then
				Skada:LogDebug("segment", "  not pinned, no real attempt: %s (time=%s damage=%s)",
					tostring(why), tostring(set.time), tostring(set.damage))
			elseif real then
				set.keep = true
				Skada:LogDebug("segment", "  pinned by alwayskeepbosses: time=%s success=%s damage=%s",
					tostring(set.time), tostring(set.success), tostring(set.damage))

				-- a kill supersedes the wipes that led to it: release the earlier
				-- pinned attempts on the same boss so a long night of progress
				-- pulls cannot fill the whole segment budget on its own. they are
				-- only unpinned, so clean_sets trims them in its own time.
				--
				-- turning dropwipes off keeps every attempt of a progress
				-- night instead, kill or no kill.
				if set.success and P.dropwipes then
					release_failed_attempts(set.gotboss, set.mobname)
				end
			end

			for i = 1, #modes do
				local mode = modes[i]
				if mode and mode.SetComplete then
					mode:SetComplete(set)
				end
			end

			-- do you want to do something?
			callbacks:Fire("Skada_SetComplete", set, curtime)

			tinsert(Skada.sets, 1, set)
			shift_window_sets(1, 1)
			Skada:Debug(format("Segment Saved: \124cffffbb00%s\124r", set.name))
		else
			return delete_set(set)
		end
	end

	-- the segment didn't have the chance to get saved
	if set.endtime == nil then
		set.endtime = curtime
		set.time = max(1, set.endtime - set.starttime)
	end

	return set
end

-- a segment at the given index was just removed from Skada.sets, so every
-- window pinned by number has to follow: the one that was watching it has
-- nothing left to show, and the ones below it shifted down by a slot.
-- Skada:DeleteSet does the same for a segment the user deletes by hand.
local function drop_window_set(index)
	for i = 1, #windows do
		local win = windows[i]
		if win then
			if tonumber(win.selectedset) == index then
				win.selectedset = "current"
				win.changed = true
			end
			if tonumber(win.restore_set) == index then
				win.restore_set = "current"
			end
		end
	end
	shift_window_sets(index + 1, -1)
end

-- recycles a trimmed segment. Skada.last may still point at it: combat_end
-- sets it just before trimming, and with setstokeep at 0 the segment it just
-- saved goes straight away. a late DBM callback falls back on Skada.last and
-- would then write into a table that is back in the pool.
local function forget_last(set)
	if set and set == Skada.last then
		Skada.last = nil
	end
	delete_set(set)
end

local function clean_sets(force)
	local numsets = 0
	local maxsets = 0
	local sets = Skada.sets

	for i = 1, #sets do
		local set = sets[i]
		if set then
			maxsets = maxsets + 1
			if not set.keep then
				numsets = numsets + 1
			end
		end
	end

	-- we trim segments without touching persistent ones.
	for i = #sets, 1, -1 do
		if (force or numsets > P.setstokeep) and not sets[i].keep then
			forget_last(tremove(sets, i))
			drop_window_set(i)
			numsets = numsets - 1
			maxsets = maxsets - 1
		end
	end

	-- because some players may enable the "always keep boss fights" option,
	-- the amount of segments kept can grow big, so we make sure to keep
	-- the player reasonable, otherwise they'll encounter memory issues.
	while maxsets > Skada.maxsets and sets[maxsets] do
		forget_last(tremove(Skada.sets, maxsets))
		drop_window_set(maxsets)
		maxsets = maxsets - 1
	end
end

-- finds a mode
local function find_mode(name)
	for i = 1, #modes do
		local mode = modes[i]
		if mode and (mode.moduleName == name or mode.localeName == name) then
			return mode
		end
	end
end

-- returns a formmatted set time
local function formatted_set_time(set)
	return Skada:FormatTime(Skada:GetSetTime(set))
end

local function summon_pet(petGUID, ownerGUID)
	local guidOrClass = guidToClass[ownerGUID]
	ownerGUID = guidToClass[guidOrClass] and guidOrClass or ownerGUID
	guidToOwner[petGUID] = ownerGUID

	if Skada.debuglog_on then
		Skada:LogDebug("pet", "summoned %s owner=%s (%s)", tostring(petGUID),
			tostring(ownerGUID), tostring(guidToName[ownerGUID]))
	end

	-- "totem > elemental" can arrive before "shaman > totem", leaving the
	-- elemental owned by the totem. re-point whatever this pet owns. the key
	-- already exists, so guidToOwner's __newindex won't mirror it: guidToClass,
	-- which FixPets reads, is written by hand.
	for guid, owner in next, guidToOwner do
		if owner == petGUID then
			guidToOwner[guid] = ownerGUID
			guidToClass[guid] = ownerGUID
		end
	end
end

-- a hunter's snake trap is the one guardian the combat log hands to nobody:
-- the hunter creates the trap (SPELL_CREATE 34600) and the snakes are summoned
-- later by a "World Invisible Trigger" (SPELL_SUMMON 57879), so every snake got
-- a row of its own, 64 of them over one raid evening (2026-10-11). the trap and
-- the trigger share no guid, so the snakes go to whoever in the group placed a
-- snake trap last. the kept ICC log has the summon 1 to 20 s after the trap;
-- the window is that with room to spare.
local snake_trap_placed, snake_trap_owner
do
	local SNAKE_TRAP, SNAKE_TRAP_EFFECT = 34600, 57879
	local SNAKE_TRAP_WINDOW = 60
	local snake_traps = {} -- [hunter guid] = when the trap went down

	function snake_trap_placed(t)
		if t.spellid == SNAKE_TRAP and t.event == "SPELL_CREATE" and guidToName[t.srcGUID] then
			snake_traps[t.srcGUID] = GetTime()
		end
	end

	-- the hunter to hand this summon to, if it is a snake trap going off
	function snake_trap_owner(t)
		if t.spellid ~= SNAKE_TRAP_EFFECT then return end

		local oldest = GetTime() - SNAKE_TRAP_WINDOW
		local owner, latest = nil, nil
		for guid, at in next, snake_traps do
			if at < oldest then
				snake_traps[guid] = nil
			elseif guidToName[guid] and (not latest or at > latest) then
				owner, latest = guid, at
			end
		end
		return owner
	end
end

local dismiss_pet
do
	local dismiss_timers = nil
	local function dismiss_handler(guid)
		if Skada.debuglog_on then
			Skada:LogDebug("pet", "dismissed %s (was owned by %s)", tostring(guid), tostring(guidToOwner[guid]))
		end
		guidToOwner[guid] = nil
		guidToClass[guid] = nil

		if dismiss_timers and dismiss_timers[guid] then
			Skada:CancelTimer(dismiss_timers[guid], true)
			dismiss_timers[guid] = nil

			if not next(dismiss_timers) then
				dismiss_timers[guid] = del(dismiss_timers[guid])
			end
		end
	end
	function dismiss_pet(guid, delay)
		if guid and guidToClass[guid] and not guidToName[guid] then
			dismiss_timers = dismiss_timers or new()
			dismiss_timers[guid] = Skada:ScheduleTimer(dismiss_handler, delay or 0.1, guid)
		end
	end
end

local function debug_pets()
	check_group()
	Skada:Print(L["Pets"])
	for guid, guidOrClass in pairs(guidToClass) do
		if guidToName[guidOrClass] then
			Skada:Printf("%s > %s", guid, classcolors.format(guidToClass[guidOrClass], guidToName[guidOrClass]))
		end
	end
end

-------------------------------------------------------------------------------
-- Windo functions

do
	local copywindow = nil

	-- add window options
	function add_window_options(self)
		local templist = {}
		local db = self.db

		local opt = {
			type = "group",
			name = function() return db.name end,
			desc = function() return format(L["Options for %s."], db.name) end,
			get = function(i) return db[i[#i]] end,
			set = function(i, val)
				db[i[#i]] = val
				Skada:ApplySettings(db.name)
			end,
			args = {
				name = {
					type = "input",
					name = L["Rename Window"],
					desc = L["Enter the name for the window."],
					order = 1,
					width = "double",
					set = function(_, val)
						val = val:trim()
						if val ~= db.name and val ~= "" then
							local oldname = db.name
							db.name = CheckDuplicate(val, windows, "name")
							if db.name ~= oldname then
								-- move options table
								O.windows.args[db.name] = O.windows.args[oldname]
								O.windows.args[oldname] = nil

								-- rename window frame
								for i = 1, #windows do
									local win = windows[i]
									if win and win.name == oldname then
										win.name = db.name
										break -- stop
									end
								end
							end

							Skada:ApplySettings(db.name)
						end
					end
				},
				display = {
					type = "select",
					name = L["Display System"],
					desc = L["Choose the system to be used for displaying data in this window."],
					order = 2,
					width = "double",
					values = function()
						local list = wipe(templist)
						for name, display in pairs(displays) do
							list[name] = display.localeName
						end
						return list
					end,
					set = function(_, display)
						db.display = display
						Private.ReloadSettings()
					end
				},
				separator1 = {
					type = "description",
					name = " ",
					order = 9,
					width = "full"
				},
				copywin = {
					type = "select",
					name = L["Copy Settings"],
					desc = L["Choose the window from which you want to copy the settings."],
					order = 10,
					hidden = true,
					values = function()
						local list = {[""] = L["None"]}
						for i = 1, #windows do
							local _db = windows[i] and windows[i].db
							if _db and _db.name ~= db.name and _db.display == db.display then
								list[_db.name] = _db.name
							end
						end
						return list
					end,
					get = function() return copywindow or "" end,
					set = function(_, val) copywindow = (val == "") and nil or val end
				},
				copyexec = {
					type = "execute",
					name = L["Copy Settings"],
					order = 11,
					hidden = true,
					disabled = function()
						return (copywindow == nil)
					end,
					func = function()
						wipe(templist)
						if copywindow then
							for i = 1, #windows do
								local _db = windows[i] and windows[i].db
								if _db and _db.name == copywindow and _db.display == db.display then
									copy(templist, _db, "name", "sticked", "x", "y", "point", "snapped", "child", "childmode")
									break
								end
							end
						end
						for k, v in pairs(templist) do
							db[k] = v
						end
						wipe(templist)
						Skada:ApplySettings(db.name)
						copywindow = nil
					end
				},
				separator2 = {
					type = "description",
					name = " ",
					order = 98,
					hidden = true,
					width = "full"
				},
				delete = {
					type = "execute",
					name = L["Delete Window"],
					desc = L["Choose the window to be deleted."],
					order = 998,
					width = "double",
					confirm = function() return L["Are you sure you want to delete this window?"] end,
					func = function() Skada:DeleteWindow(db.name, true) end
				},
				testmode = {
					type = "execute",
					name = L["Test Mode"],
					desc = L["Creates fake data to help you configure your windows."],
					order = 999,
					hidden = true,
					disabled = function() return (InCombatLockdown() or IsGroupInCombat()) end,
					func = function() Skada:TestMode() end
				}
			}
		}

		if self.display and self.display.AddDisplayOptions then
			opt.args.copywin.hidden = nil
			opt.args.copyexec.hidden = nil
			opt.args.separator2.hidden = nil
			opt.args.delete.width = nil
			opt.args.testmode.hidden = nil

			self.display:AddDisplayOptions(self, opt.args)
		else
			opt.name = function()
				return format("\124cffff0000%s\124r - %s", db.name, L["ERROR"])
			end
			opt.args.display.name = format("%s - \124cffff0000%s\124r", L["Display System"], L["ERROR"])
		end

		O.windows.args[db.name] = opt
	end
end

-- sets the selected window as a child to the current window
function set_window_child(self, win)
	if not win then
		return
	elseif type(win) == "table" then
		self.child = win
	elseif type(win) == "string" and win:trim() ~= "" then
		for i = 1, #windows do
			local w = windows[i]
			if w and w.db and w.db.name == win then
				self.child = w
				return
			end
		end
	end
end

-- destroy a window
function Window:Destroy()
	if self.display and self.display.Destroy then
		self.display:Destroy(self)
	end

	self.name = nil
	self.display = nil
	self.parentmode = nil
	self.selectedset = nil
	self.selectedmode = nil

	local name = self.db.name or Skada.windowdefaults.name
	O.windows.args[name] = del(O.windows.args[name], true)

	Window.del(self)
end

-- change window display
function Window:SetDisplay(name, isnew)
	if name ~= self.db.display or self.display == nil then
		if self.display and self.display.Destroy then
			self.display:Destroy(self)
		end

		if isnew then -- don't use unexisting display!
			name = displays[name] and name or "legacy"
			name = displays[name] and name or "inline"
			name = displays[name] and name or "broker"
		end

		self.db.display = name
		self.display = displays[self.db.display]
		add_window_options(self)
	end
end

-- checks if the window can show total bar/text
local function can_show_total(db, mode, set)
	-- totals aren't show if:
	--	[1] disabled globally or for the window
	--	[2] the display doesn't support totals
	--	[3] then mode doesn't show totals (missing GetSetSummary function)
	--	[4] not a group segment or a total segment.
	if
		(not P.showtotals and not db.showtotals) -- [1]
		or (not display_with_totals[db.display]) --  [2]
		or (not mode or not mode.GetSetSummary) --  [3]
		or (not set.type or set.type == "none" and set.name ~= L["Total"]) -- [4]
	then
		return false
	end

	return true
end

-- tell window to update the display of its dataset, using its display provider.
function Window:UpdateDisplay()
	-- hidden window? nothing to do.
	if not self:IsShown() then
		return
	elseif self.selectedmode then
		local set = self:GetSelectedSet()
		if set then
			if self.selectedmode.Update then
				self.selectedmode:Update(self, set)
			else
				Skada:Printf("Mode \124cffffbb00%s\124r does not have an Update function!", self.selectedmode.localeName or self.selectedmode.moduleName)
			end

			if can_show_total(self.db, self.selectedmode, set) then
				local value, valuetext = self.selectedmode:GetSetSummary(set, self)
				if value or valuetext then
					if not value then
						value = 0
						for i = 1, #self.dataset do
							local data = self.dataset[i]
							if data and data.id then
								value = value + data.value
							end
						end
					end

					local d = self:nr(0)
					d.id = "total"
					d.label = L["Total"]
					d.text = self.class and format("%s (%s)", d.label, L[self.class]) or nil
					d.ignore = true
					d.value = value + 1 -- to be always first
					d.valuetext = valuetext or tostring(value)
					d.icon = P.moduleicons and self.selectedmode.metadata and self.selectedmode.metadata.icon or Skada.logo
				end
			end
		end
	elseif self.selectedset then
		local set = self:GetSelectedSet()

		for i = 1, #modes do
			local mode = modes[i]
			if mode then
				local d = self:nr(i)

				d.id = mode.moduleName
				d.label = mode.localeName
				d.icon = P.moduleicons and mode.metadata and mode.metadata.icon or nil
				d.value = 1

				if set and mode.GetSetSummary then
					local value, valuetext = mode:GetSetSummary(set, self)
					d.valuetext = valuetext or tostring(value)
				end
			end
		end

		self.metadata.ordersort = true
		self.metadata.is_modelist = set and true or nil
		self.metadata.is_setlist = nil
	else
		local nr = 1
		local d = self:nr(nr)

		d.id = "total"
		d.label = L["Total"]
		d.value = 1

		nr = nr + 1
		d = self:nr(nr)

		d.id = "current"
		d.label = L["Current"]
		d.value = 1

		local sets = Skada.sets
		for i = 1, #sets do
			local set = sets[i]
			if set then
				nr = nr + 1
				d = self:nr(nr)

				d.id = tostring(set.starttime)
				_, d.label, d.valuetext = Skada:GetSetLabel(set)
				d.value = 1
				d.emphathize = set.keep
			end
		end

		self.metadata.ordersort = true
		self.metadata.is_setlist = true
	end

	if not self.metadata.maxvalue then
		self.metadata.maxvalue = 0
		if self.dataset then
			for i = 1, #self.dataset do
				local data = self.dataset[i]
				if data and data.id and data.value and data.value > self.metadata.maxvalue then
					self.metadata.maxvalue = data.value
				end
			end
		end
	end

	self.changed = nil
	self.display:Update(self)
	set_window_mode_title(self)
end

function Window:IsShown()
	return self.display:IsShown(self)
end

function Window:Show()
	self.display:Show(self)
	if self.changed then
		self:UpdateDisplay()
	end
end

function Window:Hide()
	self.display:Hide(self)
end

-- toggles window visibility
function Window:Toggle()
	if
		P.hidden or -- all windows are hidden
		self.db.hidden or -- this window is hidden
		((P.hidesolo or self.db.hideauto == 4) and not IsInGroup()) or -- hide when solo & not in a group
		((P.hidepvp or self.db.hideauto == 7) and IsInPvP()) or -- hide in pvp & not in pvp
		((P.showcombat or self.db.hideauto == 3) and not IsGroupInCombat()) or -- show in combat & not in combat
		((P.hidecombat or self.db.hideauto == 2) and IsGroupInCombat()) or -- hide in combat & in combat
		(self.db.hideauto == 5 and (Skada.insType == "raid" or Skada.insType == "party")) or -- hide in instance & in instance
		(self.db.hideauto == 6 and Skada.insType ~= "raid" and Skada.insType ~= "party") -- hide out of instance and not in instance
	then
		self:Hide()
	else
		self:Show()
	end
end

function Window:Wipe(changed)
	self:reset()
	if self.display and self.display.Wipe then
		self.display:Wipe(self)
	end

	self.changed = changed or self.changed
	if self.child and self.db.childmode == 1 then
		self.child:Wipe(changed)
	end
end

function Window:GetSelectedSet()
	return Skada:GetSet(self.selectedset)
end

function Window:SetSelectedSet(set, step)
	if step ~= nil then
		local count = #Skada.sets
		if count > 0 then
			if type(self.selectedset) == "number" then
				set = self.selectedset + step
				if set < 1 then
					set = "current"
				elseif set > count then
					set = "total"
				end
			elseif self.selectedset == "current" then
				set = (step == 1) and 1 or "total"
			elseif self.selectedset == "total" then
				set = (step == 1) and "current" or count
			end
		elseif self.selectedset == "total" then
			set = "current"
		elseif self.selectedset == "current" then
			set = "total"
		end
	end

	if set and self.selectedset ~= set then
		self.selectedset = set
		restore_window_view(self)
		if self.child and (self.db.childmode == 1 or self.db.childmode == 2) then
			self.child:SetSelectedSet(set)
		end
	end
end

function Window:DisplayMode(mode)
	if type(mode) ~= "table" then return end

	self:Wipe()
	self.selectedset = self.selectedset or "current"
	self.selectedmode = mode
	wipe(self.metadata)

	if mode.isParent then
		self.parentmode = self.parentmode ~= mode and mode or self.parentmode
		self:clean()
	elseif not self.parentmode then
		self.parentmode = mode
	end

	if mode.metadata then
		for key, value in pairs(mode.metadata) do
			self.metadata[key] = value
		end
	end

	self.changed = true

	if self.child and (self.db.childmode == 1 or self.db.childmode == 3) then
		if self.db.childmode == 1 and self.child.selectedset ~= self.selectedset then
			self.child.selectedset = self.selectedset
			self.child.changed = true
		end
		self.child:DisplayMode(mode)
	end

	Skada:UpdateDisplay()
end

function Window:FilterClass(class)
	if self.class then
		self.class = nil
	else
		self.class = class
	end

	self:Wipe()
	self:UpdateDisplay()
end

local user_sort_func
do
	local function default_sort_func(a, b)
		return a.localeName < b.localeName
	end

	function user_sort_func(a, b)
		if P.sortmodesbyusage and P.modeclicks then
			return (P.modeclicks[a.moduleName] or 0) > (P.modeclicks[b.moduleName] or 0)
		end
		return a.localeName < b.localeName
	end

	local function click_on_mode(win, id, _, button)
		if button == "LeftButton" then
			local mode = find_mode(id)
			if mode then
				if P.sortmodesbyusage then
					P.modeclicks = P.modeclicks or {}
					P.modeclicks[id] = (P.modeclicks[id] or 0) + 1
				end
				win:DisplayMode(mode)
			end
			tsort(modes, default_sort_func)
		elseif button == "RightButton" then
			win:RightClick()
		end
	end

	function Window:DisplayModes(settime)
		wipe(self.metadata)
		wipe(self.history)
		self:Wipe()

		self.selectedmode = nil
		self.metadata.title = L["Skada: Modes"]

		self.db.set = settime

		if settime == "current" or settime == "total" then
			self.selectedset = settime
		else
			local sets = Skada.sets
			for i = 1, #sets do
				local set = sets[i]
				if set and tostring(set.starttime) == settime then
					if set.name == L["Current"] then
						self.selectedset = "current"
					elseif set.name == L["Total"] then
						self.selectedset = "total"
					else
						self.selectedset = i
					end
				end
			end
		end

		tsort(modes, user_sort_func)
		self.metadata.click = click_on_mode
		self.metadata.maxvalue = 1
		self.changed = true

		if self.display.SetTitle then
			self.display:SetTitle(self, self.metadata.title)
		end

		if self.child then
			if self.db.childmode == 1 or self.db.childmode == 3 then
				self.child:DisplayModes(settime)
			elseif self.db.childmode == 2 then
				self.child:SetSelectedSet(self.selectedset)
			end
		end

		Skada:UpdateDisplay()
	end
end

do
	local function click_on_set(win, id, _, button)
		if button == "LeftButton" then
			local mode = find_mode(id)
			if mode then -- fix odd behavior
				win:DisplayMode(mode)
			else
				win:DisplayModes(id)
			end
		elseif button == "RightButton" then
			win:RightClick()
		end
	end

	function Window:DisplaySets()
		wipe(self.metadata)
		wipe(self.history)
		self:Wipe()

		self.selectedmode = nil
		self.selectedset = nil

		self.metadata.title = L["Skada: Fights"]
		if self.display.SetTitle then
			self.display:SetTitle(self, self.metadata.title)
		end

		self.metadata.click = click_on_set
		self.metadata.maxvalue = 1
		self.changed = true

		if self.child and self.db.childmode == 1 then
			self.child:DisplaySets()
		end

		Skada:UpdateDisplay()
	end
end

function Window:RightClick(bar, button)
	if self.selectedmode then
		-- only remove class filter on parent mode.
		if self.class and self.selectedmode == self.parentmode then
			self.class = nil
			self:Wipe()
			self:UpdateDisplay()
		elseif #self.history > 0 then
			local prev_mode = tremove(self.history)
			while prev_mode == self.selectedmode and #self.history > 0 do
				prev_mode = tremove(self.history)
			end
			self:DisplayMode(prev_mode)
		else
			self.class = nil
			self:DisplayModes(self.selectedset)
		end
	elseif self.selectedset then
		self.class = nil
		self:DisplaySets()
	end
	Skada:CloseMenus()
end

-------------------------------------------------------------------------------
-- windows and misc

function Skada:CreateWindow(name, db, display)
	name = name and name:trim() or db.name or self.windowdefaults.name
	if not name or name == "" then
		name = self.windowdefaults.name -- default
	else
		name = gsub(name, "^%l", strupper, 1)
	end

	local isnew = false
	if not db then
		db, isnew = new(), true
		copy(db, self.windowdefaults)

		local wins = P.windows
		wins[#wins + 1] = db
	end

	if display then
		db.display = display
	end

	db.barbgcolor = db.barbgcolor or self.windowdefaults.barbgcolor
	db.buttons = db.buttons or self.windowdefaults.buttons
	db.scale = db.scale or self.windowdefaults.scale or 1

	-- child window mode
	db.tooltippos = db.tooltippos or self.windowdefaults.tooltippos or "NONE"

	local window = Window.new()
	window.db = db

	name = CheckDuplicate(name, windows, "name")
	window.db.name = name
	window.name = name
	if G.reinstall then
		G.reinstall = nil
		window.db.mode = "Damage"
	end

	window:SetDisplay(db.display, isnew)
	if db.display and displays[db.display] then
		window.display:Create(window, isnew)
		windows[#windows + 1] = window
		window:DisplaySets()

		if isnew and find_mode("Damage") then
			restore_view(window, "current", "Damage")
		elseif window.db.set or window.db.mode then
			restore_view(window, window.db.set, window.db.mode)
		end
	else
		self:Printf("Window \"\124cffffbb00%s\124r\" was not loaded because its display module, \"\124cff00ff00%s\124r\" was not found.", name, db.display or L["Unknown"])
	end

	self:NotifyChange()
	self:ApplySettings()
	return window
end

-- window deletion
do
	local function delete_window(name)
		Skada:CloseMenus()

		for i = 1, #windows do
			local win = windows[i]
			local db = win and win.db
			if db and db.name == name then
				win:Destroy()
				tremove(windows, i)
			elseif db and db.child == name then
				db.child, db.childmode, win.child = nil, nil, nil
			end
		end

		local wins = P.windows
		for i = 1, #wins do
			local win = wins[i]
			if win and win.name == name then
				O.windows.args[name] = del(O.windows.args[name], true)
				tremove(wins, i)
			elseif win and win.sticked and win.sticked[name] then
				win.sticked[name] = nil
			end
		end
	end

	function Skada:DeleteWindow(name, internal)
		if internal then
			delete_window(name)
			Skada:NotifyChange()
			return
		end

		if not StaticPopupDialogs["SkadaDeleteWindowDialog"] then
			StaticPopupDialogs["SkadaDeleteWindowDialog"] = {
				text = L["Are you sure you want to delete this window?"],
				button1 = L["Yes"],
				button2 = L["No"],
				timeout = 30,
				whileDead = 0,
				hideOnEscape = 1,
				OnAccept = function(self, data)
					Skada:NotifyChange()
					return delete_window(data)
				end
			}
		end
		StaticPopup_Show("SkadaDeleteWindowDialog", nil, nil, name)
	end
end

-- toggles windows visiblity
function Skada:Toggle()
	for i = 1, #windows do
		local win = windows[i]
		if win then
			win:Toggle()
		end
	end

	if toggle_timer then
		self:CancelTimer(toggle_timer, true)
		toggle_timer = nil
	end
end

-- toggles windows visibility
function Skada:ToggleWindow()
	if P.hidden then
		P.hidden = false
		self:ApplySettings()
	else
		for i = 1, #windows do
			local win = windows[i]
			if win and win:IsShown() then
				win.db.hidden = (P.showcombat ~= true)
				win:Hide()
			elseif win then
				win.db.hidden = false
				win:Show()
			end
		end
	end
end

-- global show/hide windows
function Skada:ShowHide()
	P.hidden = not P.hidden
	self:ApplySettings()
end

-- restores a view for the selected window
function restore_view(self, set, mode)
	self.selectedset = (set == "current" or set == "total" or set == "last" or (type(set) == "number" and set <= #Skada.sets)) and set or "current"
	self.changed = true

	if mode then
		self:DisplayMode(find_mode(mode) or self.selectedset)
	else
		self:DisplayModes(self.selectedset)
	end
end

-- wipes all windows
function Skada:Wipe(changed)
	for i = 1, #windows do
		local win = windows[i]
		if win and win.Wipe then
			win:Wipe(changed)
		end
	end

	-- reset windows mode swap.
	self.modes_set = false
end

function set_active(enable)
	if enable and P.hidden then
		enable = false
	end

	for i = 1, #windows do
		local win = windows[i]
		local db = win and win.db
		if db and enable and not db.hidden and not win:IsShown() then
			win:Show()
		elseif db and (not enable or db.hidden) and win:IsShown() then
			win:Hide()
		end
	end

	if not enable and P.hidedisables then
		if not Skada.disabled then
			Skada:Debug(format("%s \124cffff0000%s\124r", L["Data Collection"], L["DISABLED"]))
		end
		Skada.disabled = true
		StopWatching(Skada)
	else
		if Skada.disabled then
			Skada:Debug(format("%s \124cff00ff00%s\124r", L["Data Collection"], L["ENABLED"]))
		end
		Skada.disabled = nil
		StartWatching(Skada)
	end

	Skada:UpdateDisplay(true)
end

-------------------------------------------------------------------------------
-- mode functions

do
	-- scane modes to add column options
	local function scan_for_columns(mode)
		if type(mode) ~= "table" or mode.scanned then return end
		mode.scanned = true

		if not mode.metadata then return end

		-- add columns if available
		if mode.metadata.columns then
			Skada:AddColumnOptions(mode)
		end

		-- scan for click modes
		if mode.metadata.click1 then -- any click
			scan_for_columns(mode.metadata.click1)
		end
		if mode.metadata.click2 then -- shift-click
			scan_for_columns(mode.metadata.click2)
		end
		if mode.metadata.click3 then -- ctrl-click
			scan_for_columns(mode.metadata.click3)
		end
	end

	local function reload_mode(self)
		if not self.metadata then return end

		for i = 1, #windows do
			local win = windows[i]
			if win and win.selectedmode == self and win.metadata then
				for key, value in pairs(self.metadata) do
					win.metadata[key] = value
				end
			end
		end
	end

	function Skada:AddMode(mode, category)
		if self.total then
			verify_set(mode, self.total)
		end

		if self.current then
			verify_set(mode, self.current)
		end

		local sets = self.sets
		for i = 1, #sets do
			verify_set(mode, sets[i])
		end

		mode.Reload = mode.Reload or reload_mode
		mode.category = category or "Other"
		modes[#modes + 1] = mode

		if selected_feed == nil and P.feed ~= "" then
			self:SetFeed(P.feed)
		end

		scan_for_columns(mode)

		local modename = mode.moduleName
		for i = 1, #windows do
			local win = windows[i]
			if win then
				if win.db and modename == win.db.mode then
					restore_view(win, win.db.set, modename)
				end
				if win.Wipe then
					win:Wipe()
				end
			end
		end

		self.changed = true
	end
end

function Skada:RemoveMode(mode)
	for i = 1, #modes do
		if modes[i] == mode then
			tremove(modes, i)
		end
	end
end

-------------------------------------------------------------------------------
-- set functions

-- deletes a set
function Skada:DeleteSet(set, index)
	local sets = index ~= "current" and index ~= "total" and self.sets
	if not sets then return end

	if not (set and index) then
		for i = 1, #sets do
			local s = sets[i]
			if s and ((i == index) or (set == s)) then
				set = set or s
				index = index or i
				break
			end
		end
	end

	if set and index then
		local s = tremove(sets, index)
		callbacks:Fire("Skada_SetDeleted", index, s)
		s = delete_set(s)

		if set == self.last then
			self.last = nil
		end

		-- Don't leave windows pointing to a deleted sets
		for i = 1, #windows do
			local win = windows[i]
			if win then
				if win.selectedset == index or win:GetSelectedSet() == set then
					win.selectedset = "current"
					win.changed = true
				elseif (tonumber(win.selectedset) or 0) > index then
					win.selectedset = win.selectedset - 1
					win.changed = true
				end
				restore_window_view(win)
			end
		end

		self:Wipe()
		self:UpdateDisplay(true)
	end
end

-------------------------------------------------------------------------------
-- tooltip functions

-- sets the tooltip position
local GetScreenWidth = GetScreenWidth
function Skada:SetTooltipPosition(tooltip, frame, display, win)
	local db = win and win.db
	if db and db.tooltippos and db.tooltippos ~= "NONE" then
		tooltip:SetOwner(UIParent, "ANCHOR_NONE")

		local anchor = strfind(db.tooltippos, "TOP") and "TOP" or "BOTTOM"
		if strfind(db.tooltippos, "LEFT") or strfind(db.tooltippos, "RIGHT") then
			anchor = format("%s%s", anchor, strfind(db.tooltippos, "LEFT") and "RIGHT" or "LEFT")
			tooltip:SetPoint(anchor, frame, db.tooltippos)
		elseif anchor == "TOP" then
			tooltip:SetPoint("BOTTOM", frame, anchor)
		else
			tooltip:SetPoint("TOP", frame, anchor)
		end
	elseif P.tooltippos == "default" then
		tooltip:SetOwner(UIParent, "ANCHOR_NONE")
		tooltip:SetPoint("BOTTOMRIGHT", "UIParent", "BOTTOMRIGHT", -40, 40)
	elseif P.tooltippos == "cursor" then
		tooltip:SetOwner(frame, "ANCHOR_CURSOR")
	elseif P.tooltippos == "smart" and frame then
		if display == "inline" then
			tooltip:SetOwner(frame, "ANCHOR_CURSOR")
			return
		end

		-- use effective scale so the tooltip doesn't become dumb
		-- if the window is scaled up.
		local s = frame:GetEffectiveScale() + 0.5
		local top = frame:GetTop() * s -- frame top

		tooltip:SetOwner(frame, "ANCHOR_PRESERVE")
		tooltip:ClearAllPoints()

		if (frame:GetLeft() * s) < (GetScreenWidth() * 0.5) then
			tooltip:SetPoint("TOPLEFT", frame, "TOPRIGHT")
		else
			tooltip:SetPoint("TOPRIGHT", frame, "TOPLEFT")
		end
	elseif frame then
		local anchor = strfind(P.tooltippos, "top") and "TOP" or "BOTTOM"
		anchor = format("%s%s", anchor, strfind(P.tooltippos, "left") and "RIGHT" or "LEFT")
		tooltip:SetOwner(frame, "ANCHOR_NONE")
		tooltip:SetPoint(anchor, frame, P.tooltippos)
	end
end

do
	local function value_sort(a, b)
		if not a or a.value == nil then
			return false
		elseif not b or b.value == nil then
			return true
		elseif a.value < b.value then
			return false
		elseif a.value > b.value then
			return true
		elseif not a.label then
			return false
		elseif not b.label then
			return true
		else
			return a.label > b.label
		end
	end

	local white = HIGHLIGHT_FONT_COLOR
	local function add_subview_lines(tooltip, win, mode, id, label, class)
		if not (type(mode) == "table" and mode.Update) then return end

		local set = win and win:GetSelectedSet()
		if not set then return end

		-- windows should have separate tooltip tables in order
		-- to display different numbers for same spells for example.
		win.ttwin = win.ttwin or Window.new(win)
		win.ttwin:reset()

		if mode.Enter then
			mode:Enter(win.ttwin, id, label, class)
		end

		-- tooltip title
		tooltip:AddLine(win.ttwin.title or mode.title or mode.localeName)

		-- mode:Update(win, set, info1)
		if mode.Tooltip then
			mode:Update(win.ttwin, set, mode:Tooltip(win.ttwin, set, id, label, tooltip, class))
		else
			mode:Update(win.ttwin, set)
		end

		local dataset = win.ttwin.dataset
		local num_dataset = dataset and #dataset
		if not num_dataset or num_dataset == 0 then
			return
		elseif not mode.metadata or not mode.metadata.ordersort then
			tsort(dataset, value_sort)
		end

		local maxnr, nr = IsShiftKeyDown() and 10 or P.tooltiprows, 0
		for i = 1, num_dataset do
			local data = dataset[i]
			if data and data.id and not data.ignore and nr < maxnr then
				nr = nr + 1
				local color = white

				if data.color then
					color = data.color
				elseif data.class and Skada.validclass[data.class] then
					color = classcolors(data.class)
				end

				local title = data.text or data.label
				title = (data.spellid and data.icon) and format("|T%s:16:16:0:0:64:64:6:58:6:58|t %s", data.icon, title) or title
				title = (mode.metadata and mode.metadata.showspots) and format("\124cffffffff%d.\124r %s", nr, title) or title
				tooltip:AddDoubleLine(title, data.valuetext, color.r, color.g, color.b)
			elseif nr >= maxnr then
				break -- no need to continue
			end
		end

		if mode.Enter then
			tooltip:AddLine(" ")
		end
	end

	local total_noclick = Private.total_noclick

	local function add_submode_lines(mode, win, id, label, tooltip, class)
		if mode and not total_noclick(win.selectedset, mode) then
			add_subview_lines(tooltip, win, mode, id, label, class)
		end
	end

	local AddKeyLine = Private.AddKeyLine
	local function add_click_lines(mode, label, win, t, key)
		if type(mode) == "function" then
			AddKeyLine(t, key, label or L["Unknown"])
		elseif not total_noclick(win.selectedset, mode) then
			AddKeyLine(t, key, label or mode.localeName)
		end
	end

	local date = date
	local segment_types = Skada.segment_types

	local function show_set_info(set, t)
		if not set then return end

		t:AddLine(set.name)

		if set.diff then
			t:AddDoubleLine(L["Type"], format("%s (%s)", segment_types[set.type] or set.type, set.diff), nil, nil, nil, 1, 1, 1)
		else
			t:AddDoubleLine(L["Type"], segment_types[set.type] or set.type, nil, nil, nil, 1, 1, 1)
		end

		if set.gotboss and set.success then
			t:AddDoubleLine(L["BOSS"], set.mobname, nil, nil, nil, 0, 1, 0)
		elseif set.gotboss then
			t:AddDoubleLine(L["BOSS"], set.mobname, nil, nil, nil, 1, 0, 0)
		elseif set.type == "pvp" or set.type == "arena" then
			t:AddDoubleLine(L["Zone"], set.mobname, nil, nil, nil, 1, 1, 0)
		else
			t:AddDoubleLine(L["ENEMY"], set.mobname, nil, nil, nil, 1, 1, 1)
		end

		t:AddLine(" ")
		t:AddDoubleLine(L["Start"], date("%x %X", set.starttime), nil, nil, nil, 1, 1, 1)
		t:AddDoubleLine(L["End"], set.endtime and date("%x %X", set.endtime) or "??", nil, nil, nil, 1, 1, 1)
		t:AddDoubleLine(L["Duration"], Skada:FormatTime(set.time, true), nil, nil, nil, 1, 1, 1)
	end

	function Skada:ShowTooltip(win, id, label, bar, class)
		if self.testMode or not P.tooltips or (bar and bar.ignore) then return end

		local md = win and win.metadata
		local t = md and GameTooltip
		if not t then return end

		if P.informativetooltips and (md.is_setlist or md.is_modelist) then
			if md.is_modelist then
				t:ClearLines()
				add_subview_lines(t, win, find_mode(id), id, label)
				t:Show()
			elseif id ~= "total" and id ~= "current" then
				t:ClearLines()
				show_set_info(self:GetSet(id, true), t)
				t:Show()
			end
			return
		end

		local hasClick = md.click1 or md.click2 or md.click3 or md.filterclass
		if not hasClick and not md.tooltip then return end

		t:ClearLines()

		if md.tooltip then
			local numLines = t:NumLines()
			md.tooltip(win, id, label, t)

			if t:NumLines() ~= numLines and hasClick then
				t:AddLine(" ")
			end
		end

		if P.informativetooltips then
			add_submode_lines(md.click1, win, id, label, t, class)
			add_submode_lines(md.click2, win, id, label, t, class)
			add_submode_lines(md.click3, win, id, label, t, class)
		end

		if md.post_tooltip then
			local numLines = t:NumLines()
			md.post_tooltip(win, id, label, t)

			if numLines > 0 and t:NumLines() ~= numLines and hasClick then
				t:AddLine(" ")
			end
		end

		if md.click1 then
			add_click_lines(md.click1, md.click1_label, win, t, L["Left-Click"])
		end
		if md.click2 then
			add_click_lines(md.click2, md.click2_label, win, t, L["Shift+Left-Click"])
		end
		if md.click3 then
			add_click_lines(md.click3, md.click3_label, win, t, L["Ctrl+Left-Click"])
		end
		if md.filterclass then
			AddKeyLine(t, L["Alt+Left-Click"], L["Toggle Class Filter"])
		end

		t:Show()
	end
end

-------------------------------------------------------------------------------
-- slash commands

local function generate_total()
	local sets = Skada.sets
	if not sets or #sets == 0 then return end

	Skada.sets[0] = create_set(L["Total"], Skada.sets[0])
	Skada.total = Skada.sets[0]

	local total = Skada.total
	total.starttime = nil
	total.endtime = nil

	for i = 1, #sets do
		local set = sets[i]
		for k, v in pairs(set) do
			if k == "starttime" and (not total.starttime or v < total.starttime) then
				total.starttime = v
			elseif k == "endtime" and (not total.endtime or v > total.endtime) then
				total.endtime = v
			elseif type(v) == "number" and k ~= "starttime" and k ~= "endtime" then
				total[k] = (total[k] or 0) + v
			end
		end

		local set_actors = set.actors
		local total_actors = total.actors

		for name, p in pairs(set_actors) do
			if not p.enemy then
				local actor = total_actors[name] or new()

				for k, v in pairs(p) do
					if (type(v) == "string" or k == "spec" or k == "flag") then
						actor[k] = actor[k] or v
					elseif type(v) == "number" then
						actor[k] = (actor[k] or 0) + v
					end
				end

				total_actors[name] = actor
			end
		end
	end

	ReloadUI()
end

local Print = Private.Print
local report_channels, report_help
local UnitExists, UnitName = UnitExists, UnitName
local function slash_command(param)
	local cmd, arg1, arg2, arg3 = Skada:GetArgs(param, 4)
	cmd = (cmd and cmd ~= "") and strlower(cmd) or cmd

	if cmd == "pets" or cmd == "pet" then
		debug_pets()
	elseif cmd == "reset" then
		Skada:Reset(IsShiftKeyDown())
	elseif cmd == "reinstall" then
		Skada:Reinstall()
	elseif cmd == "newsegment" or cmd == "new" then
		Skada:NewSegment()
	elseif cmd == "newphase" or cmd == "phase" then
		Skada:NewPhase()
	elseif cmd == "stopsegment" or cmd == "stop" then
		Skada:StopSegment(nil, arg1)
	elseif cmd == "resumesegment" or cmd == "resume" then
		Skada:ResumeSegment(nil, arg1)
	elseif cmd == "toggle" then
		Skada:ToggleWindow()
	elseif cmd == "show" then
		if P.hidden then
			P.hidden = false
			Skada:ApplySettings()
		end
	elseif cmd == "hide" then
		if not P.hidden then
			P.hidden = true
			Skada:ApplySettings()
		end
	elseif cmd == "debug" then
		P.debug = not P.debug
		Skada:Print("Debug mode " .. (P.debug and ("\124cff00ff00" .. L["ENABLED"] .. "\124r") or ("\124cffff0000" .. L["DISABLED"] .. "\124r")))
	elseif cmd == "log" or cmd == "debuglog" then
		local sub = arg1 and strlower(arg1) or ""
		if sub == "clear" then
			Private.ClearDebugLog()
			Skada:Print("Debug log cleared.")
		elseif sub == "verbose" then
			local on, verb = Private.ToggleDebugLog(true, true)
			Skada:Printf("Debug log: \124cff00ff00%s\124r (verbose: %s)", tostring(on), tostring(verb))
		elseif sub == "off" then
			Private.ToggleDebugLog(false)
			Skada:Print("Debug log: \124cffff0000off\124r")
		elseif sub == "on" then
			local on, verb = Private.ToggleDebugLog(true, false)
			Skada:Printf("Debug log: \124cff00ff00%s\124r (verbose: %s)", tostring(on), tostring(verb))
		else
			local on, verb, lines, sessions = Private.DebugLogStatus()
			Skada:Printf("Debug log: %s, verbose: %s, lines: %d, sessions: %d", tostring(on), tostring(verb), lines, sessions)
			Skada:Print("/skada log on | verbose | off | clear")
			Skada:Print("Saved to SkadaDebugLog on /reload or logout.")
		end
	elseif cmd == "config" or cmd == "options" then
		Private.OpenOptions()
	elseif cmd == "memorycheck" or cmd == "memory" or cmd == "ram" then
		Skada:CheckMemory()
	elseif cmd == "import" and Skada.ProfileImport then
		Skada:ProfileImport()
	elseif cmd == "export" and Skada.ProfileExport then
		Skada:ProfileExport()
	elseif cmd == "about" or cmd == "info" then
		InterfaceOptionsFrame_OpenToCategory(folder)
	elseif cmd == "version" or cmd == "ver" or cmd == "checkversion" then
		Skada:Printf("\124cffffbb00%s\124r: %s - \124cffffbb00%s\124r: %s", L["Version"], Skada.version, L["Date"], Skada.date)
		check_version()
	elseif cmd == "website" or cmd == "github" then
		Skada:Printf("\124cffffbb00%s\124r", Skada.website)
	elseif (cmd == "target" or cmd == "cid") and UnitExists("target") then
		local guid = UnitGUID("target")
		Skada:Printf("[\124cffffbb00%s\124r] %s (%s)", GetCreatureId(guid), UnitName("target"), guid)
	elseif cmd == "timemesure" or cmd == "measure" then
		if P.timemesure == 2 then
			P.timemesure = 1
			Skada:Printf("%s: %s", L["Time Measure"], L["Activity Time"])
			Skada:ApplySettings()
		elseif P.timemesure == 1 then
			P.timemesure = 2
			Skada:Printf("%s: %s", L["Time Measure"], L["Effective Time"])
			Skada:ApplySettings()
		end
	elseif cmd == "numformat" then
		P.numberformat = P.numberformat + 1
		if P.numberformat > 3 then
			P.numberformat = 1
		end
		Skada:ApplySettings()
	elseif cmd == "total" or cmd == "generate" then
		generate_total()
	elseif cmd == "report" then
		if not Skada:CanReset() then
			Skada:Print(L["There is nothing to report."])
			return
		end

		local chan = arg1 and arg1:trim()
		local report_mode_name = arg2 or "Damage"
		local num = tonumber(arg3) or 10

		-- automatic
		if chan == "auto" and IsInGroup() then
			chan = IsInRaid() and "raid" or "party"
		end

		-- Sanity checks.
		report_channels = report_channels or {self = true, say = true, yell = true, guild = true, officer = true, party = true, raid = true, auto = true}
		if chan and report_channels[strlower(chan)] and report_mode_name then
			Skada:Report(chan, "preset", report_mode_name, "current", num)
		else
			Skada:Print(L["Usage:"])
			Skada:Printf("%-20s", "/skada report [\124cffffff33channel\124r] [\124cffffff33mode\124r] [\124cffffff33numlines\124r]")
			if not report_help then
				local temp = new()
				for name in next, report_channels do
					temp[#temp + 1] = name
				end
				report_help = format("\124cffffff33channel\124r: %s", table.concat(temp, ", "))
				temp = del(temp)
			end
			Skada:Printf(report_help)
		end
	else
		Skada:Print(L["Commands:"])
		Print("\124cffffaeae/skada\124r \124cffffff33report\124r [channel] [mode] [lines]")
		Print("\124cffffaeae/skada\124r \124cffffff33toggle\124r / \124cffffff33show\124r / \124cffffff33hide\124r")
		Print("\124cffffaeae/skada\124r \124cffffff33newsegment\124r / \124cffffff33newphase\124r")
		Print("\124cffffaeae/skada\124r \124cffffff33numformat\124r / \124cffffff33measure\124r")
		Print("\124cffffaeae/skada\124r \124cffffff33import\124r / \124cffffff33export\124r")
		Print("\124cffffaeae/skada\124r \124cffffff33about\124r / \124cffffff33version\124r / \124cffffff33website\124r")
		Print("\124cffffaeae/skada\124r \124cffffff33reset\124r / \124cffffff33reinstall\124r")
		Print("\124cffffaeae/skada\124r \124cffffff33config\124r / \124cffffff33debug\124r")
		Print("\124cffffaeae/skada\124r \124cffffff33log\124r [on | verbose | off | clear]")
	end
end

-------------------------------------------------------------------------------
-- feed functions

function Skada:SetFeed(name)
	if name and feeds[name] then
		selected_feed = feeds[name]
		self:UpdateDisplay()
	end
end

function Skada:AddFeed(name, func)
	feeds[name] = func
end

function Skada:RemoveFeed(name)
	feeds[name] = nil
end

-------------------------------------------------------------------------------

function Skada:PLAYER_ENTERING_WORLD()
	userGUID = self.userGUID or UnitGUID("player")
	self.userGUID = userGUID

	self:CheckZone()
	if was_in_party == nil then
		roster_timer = self:ScheduleTimer("UpdateRoster", 1)
	end

	-- force reset for old structure
	if self.sets.sets then
		self:Reset(true)
	end

	tsort(modes, user_sort_func)
	self:ApplySettings()
end

function Skada:PLAYER_LEAVING_WORLD()
	if not self.inCombat then return end
	P.inCombat = true
	self:LogDebug("segment", "leaving the world (release, loading screen or reload) ends the segment")
	combat_end()
end

do
	local UnitIterator = Skada.UnitIterator
	local AddCombatant = Private.AddCombatant
	local last_check_group = nil

	function check_group()
		-- throttle group check.
		local checkTime = GetTime()
		if not last_check_group or (checkTime - last_check_group) > 0.5 then
			last_check_group = checkTime -- update cooldown

			-- wipe tables
			wipe(guidToUnit)
			wipe(guidToClass)
			wipe(guidToName)

			-- put back summoned pets
			for petGUID, ownerGUID in pairs(guidToOwner) do
				guidToClass[petGUID] = ownerGUID
			end

			-- add combatants
			for unit, owner in UnitIterator() do
				AddCombatant(unit, owner)
			end

			-- remove pet if the owner is gone
			for petGUID, ownerGUID in pairs(guidToOwner) do
				if not guidToClass[ownerGUID] then
					guidToOwner[petGUID] = nil
					guidToClass[petGUID] = nil
					guidToUnit[petGUID] = nil
				end
			end
		end
	end
end

do
	local IsInInstance = IsInInstance
	local was_in_instance, was_in_pvp

	function Skada:CheckZone()
		local inInstance, instanceType = IsInInstance()
		local isininstance = inInstance and (instanceType == "party" or instanceType == "raid") or false
		local isinpvp = IsInPvP()

		if isininstance and was_in_instance ~= nil and not was_in_instance and P.reset.instance ~= 1 and self:CanReset() then
			if P.reset.instance == 3 then
				self:ShowPopup(nil, true)
			else
				self:Reset()
			end
		end

		if P.hidepvp then
			if isinpvp then
				set_active(false)
			elseif was_in_pvp then
				set_active(true)
			end
		end

		if self.insType == "arena" and instanceType ~= "arena" then
			self:SendMessage("COMBAT_ARENA_END")
		elseif self.insType ~= instanceType then
			self:SendMessage("ZONE_TYPE_CHANGED", instanceType, self.insType)
		end

		self.insDiff = isininstance and self:GetInstanceDiff() or nil
		self.insType = instanceType

		self:LogDebug("zone", "%s: instanceType=%s diff=%s inInstance=%s inPvP=%s",
			tostring(GetRealZoneText and GetRealZoneText()), tostring(self.insType),
			tostring(self.insDiff), tostring(isininstance), tostring(isinpvp))

		was_in_instance = (isininstance == true)
		was_in_pvp = (isinpvp == true)
		self:Toggle()
	end
end

do
	local version_count = 0

	function check_version()
		Skada:SendComm(nil, nil, "VersionCheck", Skada.version)
		if version_timer then
			Skada:CancelTimer(version_timer, true)
			version_timer = nil
		end
	end

	-- pack major.minor.patch into one comparable number, a thousand per slot.
	-- simply deleting the dots made every component share a decimal column, so
	-- "1.9.10" came out as 1910 against 196 for "1.9.6" and a newer patch read
	-- as a hugely newer version. anything unparsable stays 0 and is ignored.
	function convert_version(ver)
		if type(ver) == "number" then
			return ver
		elseif type(ver) ~= "string" then
			return 0
		end

		local major, minor, patch = strmatch(ver, "^(%d+)%.(%d+)%.(%d+)")
		if not major then
			major, minor = strmatch(ver, "^(%d+)%.(%d+)")
			patch = 0
		end
		if not major then
			return tonumber(strmatch(ver, "^%d+")) or 0
		end

		return (tonumber(major) or 0) * 1000000 + (tonumber(minor) or 0) * 1000 + (tonumber(patch) or 0)
	end

	function Skada:VersionCheck(sender, version)
		if sender and version then
			version = convert_version(version)
			local ver = self.version_num or convert_version(self.version)
			self.version_num = ver
			if not (version and ver) or self.versionChecked then
				return
			elseif version > ver then
				self:Printf(L["Skada is out of date. You can download the newest version from \124cffffbb00%s\124r"], self.website)
			elseif version < ver then
				self:SendComm("WHISPER", sender, "VersionCheck", self.version)
			end

			self.versionChecked = true
		end
	end

	function check_for_join_and_leave()
		if not IsInGroup() and was_in_party then
			if P.reset.leave == 3 and Skada:CanReset() then
				Skada:ShowPopup(nil, true)
			elseif P.reset.leave == 2 and Skada:CanReset() then
				Skada:Reset()
			end

			if P.hidesolo then
				set_active(false)
			end
		end

		if IsInGroup() and not was_in_party then
			if P.reset.join == 3 and Skada:CanReset() then
				Skada:ShowPopup(nil, true)
			elseif P.reset.join == 2 and Skada:CanReset() then
				Skada:Reset()
			end

			if P.hidesolo and not (P.hidepvp and IsInPvP()) then
				set_active(true)
			end
		end

		was_in_party = IsInGroup()
	end

	local GetGroupTypeAndCount = Skada.GetGroupTypeAndCount
	function Skada:UpdateRoster()
		check_for_join_and_leave()
		check_group()

		if self.debuglog_on then
			Private.LogDebugRoster("UpdateRoster")
		end

		-- version check
		local t, _, count = GetGroupTypeAndCount()
		if t == "party" then
			count = count + 1
		end

		if count ~= version_count then
			if count > 1 and count > version_count then
				version_timer = version_timer or Skada:ScheduleTimer(check_version, 10)
			end
			version_count = count
		end

		Skada:SendMessage("GROUP_ROSTER_UPDATE")

		if roster_timer then
			Skada:CancelTimer(roster_timer, true)
			roster_timer = nil
		end
	end
end

do
	local UnitHasVehicleUI = UnitHasVehicleUI
	local groupUnits = Skada.Units.group

	function Skada:UNIT_PET(owners)
		for owner in pairs(owners) do
			local unit = groupUnits[owner] and format("%spet", owner)
			local guid = unit and UnitGUID(unit)
			if guid then
				guidToOwner[guid] = UnitGUID(owner)
			end
		end
	end

	-- the roster skips names the client has not loaded yet, add them once known
	local AddCombatant = Private.AddCombatant
	function Skada:UNIT_NAME_UPDATE(units)
		for unit in pairs(units) do
			local guid = groupUnits[unit] and UnitGUID(unit)
			if guid and not guidToName[guid] then
				AddCombatant(unit)
				if guidToName[guid] then
					self:LogDebug("roster", "name loaded: unit=%s name=%s guid=%s", unit, guidToName[guid], guid)
				end
			end
		end
	end

	local function CheckVehicle(unit)
		local guid = unit and UnitGUID(unit)
		if not guid or not guidToName[guid] then
			return
		elseif UnitHasVehicleUI(unit) then
			local prefix, id, suffix = strmatch(unit, "([^%d]+)([%d]*)(.*)")
			local vUnitId = format("%spet%s%s", prefix, id, suffix)
			if UnitExists(vUnitId) then
				guidToOwner[UnitGUID(vUnitId)] = guid
				vehicles[guid] = UnitGUID(vUnitId)
			end
		elseif vehicles[guid] then
			-- delayed for a reason (2 x MAINMENU_SLIDETIME).
			dismiss_pet(vehicles[guid], 0.6)
		end
	end

	function Skada:CheckVehicle(units)
		for unit in pairs(units) do
			if groupUnits[unit] then
				CheckVehicle(unit)
			end
		end
	end
end

-------------------------------------------------------------------------------

function Skada:CanReset()
	local total_actors = self.total and self.total.actors
	if total_actors and next(total_actors) then
		return true
	end

	local sets = self.sets

	if not sets then
		return false
	end

	for i = 1, #sets do
		local set = sets[i]
		if set and not set.keep then
			return true
		end
	end

	return false
end

function Skada:Reset(force)
	if self.testMode then return end

	if force then
		local n = #self.sets
		for i = n, 1, -1 do
			delete_set(tremove(self.sets, i))
		end
	elseif not self:CanReset() then
		self:Wipe()
		self:UpdateDisplay(true)
		self:Print(L["There is no data to reset."])
		return
	end

	self:Wipe()
	check_group()

	if self.current ~= nil then
		self.current = create_set(L["Current"], self.current)
	end

	if self.total ~= nil then
		self.total = create_set(L["Total"], self.total)
		self.sets[0] = self.total
	end

	self.last = nil

	clean_sets(true)

	for i = 1, #windows do
		local win = windows[i]
		if win and win.selectedset ~= "total" then
			win.selectedset = "current"
			win.changed = true
			restore_window_view(win)
		end
	end

	dataobj.text = "n/a"
	self:UpdateDisplay(true)
	self:Notify(L["All data has been reset."])
	callbacks:Fire("Skada_DataReset")
	StaticPopup_Hide("SkadaCommonConfirmDialog")
	self:CloseMenus()
end

function Skada:UpdateDisplay(force)
	self.changed = self.changed or force

	if type(selected_feed) == "function" then
		local feedtext = selected_feed()
		if feedtext then
			dataobj.text = feedtext
		end
	end

	for i = 1, #windows do
		local win = windows[i]
		if win and (self.changed or win.changed or (self.current and (win.selectedset == "current" or win.selectedset == "total"))) then
			win:UpdateDisplay()
		end
	end

	self.changed = nil
end

-------------------------------------------------------------------------------
-- format functions

do
	local date = date
	local function set_label_format(name, starttime, endtime, fmt, dye)
		fmt = max(1, min(8, fmt or P.setformat or 3))

		local namelabel, timelabel = name or L["Unknown"], ""
		if starttime and endtime and fmt > 1 then
			local duration = SecondsToTime(endtime - starttime, false, false, 2)

			if fmt == 2 then
				timelabel = dye and format("\124cffffff00%s\124r", duration) or duration
			elseif fmt == 3 then
				timelabel = format(dye and "%s \124cffffff00(%s)\124r" or "%s (%s)", date("%H:%M", starttime), duration)
			elseif fmt == 4 then
				timelabel = format(dye and "%s \124cffffff00(%s)\124r" or "%s (%s)", date("%I:%M %p", starttime), duration)
			elseif fmt == 5 then
				timelabel = format(dye and "\124cffffff00%s - %s\124r" or "%s - %s", date("%H:%M", starttime), date("%H:%M", endtime))
			elseif fmt == 6 then
				timelabel = format(dye and "\124cffffff00%s - %s\124r" or "%s - %s", date("%I:%M %p", starttime), date("%I:%M %p", endtime))
			elseif fmt == 7 then
				timelabel = format(dye and "\124cffffff00%s - %s\124r" or "%s - %s", date("%H:%M:%S", starttime), date("%H:%M:%S", endtime))
			elseif fmt == 8 then
				timelabel = format(dye and "\124cffffff00%s - %s\124r \124cffffff00(%s)\124r" or "%s - %s (%s)", date("%H:%M", starttime), date("%H:%M", endtime), duration)
			end
		end

		if #namelabel == 0 or #timelabel == 0 then
			return format("%s%s", namelabel, timelabel), namelabel, timelabel
		elseif strmatch(timelabel, "^%p") then
			return format("%s %s", namelabel, timelabel), namelabel, timelabel
		else
			return format("%s: %s", namelabel, timelabel), namelabel, timelabel
		end
	end

	function Skada:SetLabelFormats()
		local ret, start = {}, 1631547006
		for i = 1, 8 do
			ret[i] = set_label_format(L["Hogger"], start, start + 380, i)
		end
		return ret
	end

	function Skada:GetSetLabel(set, dye)
		if not set then return "" end
		return set_label_format(set.name, set.starttime, set.endtime or time(), nil, dye)
	end

	function set_window_mode_title(self)
		if
			not self.db.enabletitle or -- title bar disabled
			not self.selectedmode or -- window has no selected mode
			not self.selectedmode.moduleName or -- selected mode isn't a valid mode
			not self.selectedset  -- window has no selected set
		then
			return
		end

		local name = self.selectedmode.title or self.selectedmode.localeName
		local savemode = self.selectedmode.moduleName

		if self.parentmode then
			name = self.selectedmode.localeName or name
			savemode = self.parentmode.moduleName or savemode
		end

		self.db.set = self.selectedset
		self.db.mode = savemode

		if self.changed and self.title then
			self.title = nil
		elseif self.title and self.title ~= name then
			name = self.title
		end

		if self.db.display == "bar" then
			-- title set enabled?
			if self.db.titleset and self.selectedmode.metadata and not self.selectedmode.metadata.notitleset then
				if self.selectedset == "current" then
					name = format("%s%s %s", name, strfind(name, ":") and " -" or ":", L["Current"])
				elseif self.selectedset == "total" then
					name = format("%s%s %s", name, strfind(name, ":") and " -" or ":", L["Total"])
				else
					local set = self:GetSelectedSet()
					if set then
						name = format("%s%s %s", name, strfind(name, ":") and " -" or ":", Skada:GetSetLabel(set))
					end
				end
			end
			-- combat timer enabled?
			if self.db.combattimer and (self.selectedset == "current" or self.selectedset == "last") and (Skada.current or Skada.last) then
				name = format("[%s] %s", formatted_set_time(Skada.current or Skada.last), name)
			end
		end

		self.metadata.title = name
		if self.display.SetTitle then
			self.display:SetTitle(self, name)
		end
	end
end

function restore_window_view(self, set, mode)
	if self.history[1] then
		wipe(self.history)
		self.title = nil
		self:clean()
	end

	-- force menu to close and let Skada handle the rest
	Skada:CloseMenus()
	restore_view(self, set or self.selectedset, mode or self.db.mode)
end

-------------------------------------------------------------------------------

function dataobj:OnEnter()
	if Skada.Tooltip then Skada.Tooltip:Show(self) end
end

function dataobj:OnLeave()
	if Skada.Tooltip then Skada.Tooltip:Hide() end
end

function dataobj:OnClick(button)
	if Skada.Tooltip then Skada.Tooltip:Hide() end
	if button == "LeftButton" and IsControlKeyDown() then
		P.hidden = not P.hidden
		Skada:ApplySettings()
		if Skada.Tooltip and MouseIsOver(self) then Skada.Tooltip:Show(self) end
	elseif button == "LeftButton" and IsShiftKeyDown() then
		Skada:ShowPopup()
	elseif button == "LeftButton" then
		Skada:ToggleWindow()
		if Skada.Tooltip and MouseIsOver(self) then Skada.Tooltip:Show(self) end
	elseif button == "RightButton" then
		Skada:OpenMenu()
	end
end

local function snapshot_coords(self)
	if not self.SkadaPressed then
		self.SkadaCoords = {self.icon:GetTexCoord()}
	end
end

local function restore_coords(self)
	if self.SkadaCoords then
		self.icon:SetTexCoord(unpack(self.SkadaCoords))
	end
end

local function press_down(self)
	self.SkadaPressed = true
	restore_coords(self)
	self.icon:SetVertexColor(0.6, 0.6, 0.6)
end

local function press_up(self)
	restore_coords(self)
	self.icon:SetVertexColor(1, 1, 1)
	self.SkadaPressed = nil
end

local function press_hide(self)
	if self.SkadaPressed then
		restore_coords(self)
	end
	self.icon:SetVertexColor(1, 1, 1)
	self.SkadaPressed = nil
end

local function hook_button_press()
	if not DBI then return end

	local button = DBI.objects and DBI.objects[folder] or _G["LibDBIcon10_" .. folder]
	if not button or not button.icon or button.SkadaPressHooked then return end
	button.SkadaPressHooked = true

	snapshot_coords(button)
	button:HookScript("OnEnter", snapshot_coords)
	button:HookScript("OnShow", snapshot_coords)
	button:HookScript("OnMouseDown", press_down)
	button:HookScript("OnDragStart", restore_coords)
	button:HookScript("OnMouseUp", press_up)
	button:HookScript("OnDragStop", press_up)
	button:HookScript("OnHide", press_hide)
end

function Private.RefreshButton()
	if not DBI then return end

	DBI:Refresh(folder, Skada.data.profile.icon)
	if Skada.data.profile.icon.hide then
		DBI:Hide(folder)
	else
		DBI:Show(folder)
	end
	hook_button_press()
end

function Skada:NotifyChange()
	ACR:NotifyChange(folder)
end

function Skada:ApplySettings(name, hidemenu)
	if type(name) == "table" and name.db and name.db.name then
		name = name.db.name
	elseif type(name) == "boolean" then
		hidemenu = name
		name = nil
	end

	-- close dropdown menus?
	if hidemenu == true then
		Skada:CloseMenus()
	end

	-- fire callback in case modules need it
	callbacks:Fire("Skada_ApplySettings")

	for i = 1, #windows do
		local win = windows[i]
		local db = win and win.db
		if db and name and db.name == name then
			set_window_child(win, db.child)
			win.display:ApplySettings(win)
			win:Toggle()
			Skada:UpdateDisplay(true)
			return
		elseif db then
			set_window_child(win, db.child)
			win.display:ApplySettings(win)
		end
	end

	if (P.hidesolo and not IsInGroup()) or (P.hidepvp and IsInPvP()) then
		set_active(false)
	else
		set_active(true)

		for i = 1, #windows do
			local win = windows[i]
			if win then
				win:Toggle()
			end
		end
	end

	Private.SetNumberFormat(P.numbersystem)
	Private.SetValueFormat(P.brackets, P.separator)

	-- the player wasn't in combat?
	if not P.inCombat then
		Skada:UpdateDisplay(true)
		return
	end

	-- reset the flag...
	P.inCombat = false

	-- no longer in combat?
	if not InCombatLockdown() and not IsGroupInCombat() then
		Skada:UpdateDisplay(true)
		return
	end

	local set = Skada.sets[1] -- last fight
	-- unexistent/old fight? nothing to do... (imho 15 sec is fair)
	if not set or not set.endtime or Skada._time - set.endtime >= 15 then
		Skada:UpdateDisplay(true)
		return
	end

	-- reuse set and start combat.
	set = tremove(Skada.sets, 1)
	set.time, set.endtime = 0, nil
	Skada.current = setPrototype:Bind(set)
	Skada.total = setPrototype:Bind(Skada.sets[0])
	combat_start()
	Skada:UpdateDisplay(true)
end

function Private.ReloadSettings()
	for i = #windows, 1, -1 do
		local win = windows[i]
		if win and win.Destroy then
			win:Destroy()
		end
		tremove(windows, i)
	end

	-- refresh refrences
	P = Skada.data.profile
	G = Skada.data.global

	-- global references
	Skada.profile = Skada.data.profile
	Skada.global = Skada.data.global

	local wins = P.windows
	for i = 1, #wins do
		local win = wins[i]
		if win then
			Skada:CreateWindow(win.name, win)
		end
	end

	if DBI and not DBI:IsRegistered(folder) then
		DBI:Register(folder, dataobj, P.icon)
	end

	Private.RefreshButton()
	Skada.total = Skada.sets[0]
	Skada:ApplySettings()
end

-------------------------------------------------------------------------------

function Skada:OnInitialize()
	self.data = LibStub("AceDB-3.0"):New("SkadaDB", self.defaults, true)

	-- registered before the first read of data.profile: AceDB builds the
	-- profile lazily and fires OnNewProfile from that very access, so a later
	-- registration would miss a fresh install entirely.
	self.data.RegisterCallback(self, "OnNewProfile", "MarkProfileCurrent")
	-- a reset profile is back on the defaults as well. its own key: a second
	-- registration under self would replace ReloadSettings, registered below.
	self.data.RegisterCallback("SkadaRecommended", "OnProfileReset", function(event, db)
		Skada:MarkProfileCurrent(event, db)
	end)

	if type(SkadaCharDB) ~= "table" then
		SkadaCharDB = {}
	end

	-- Profiles
	local AceDBOptions = LibStub("AceDBOptions-3.0", true)
	if AceDBOptions then
		local LDS = LibStub("LibDualSpec-1.0", true)
		if LDS then LDS:EnhanceDatabase(self.data, folder) end

		O.profiles.args.general = AceDBOptions:GetOptionsTable(self.data)
		O.profiles.args.general.order = 0

		if LDS then LDS:EnhanceOptions(O.profiles.args.general, self.data) end

		-- import/export profile if found.
		if Private.AdvancedProfile then
			Private.AdvancedProfile(O.profiles.args)
		end
	end

	-- global references
	self.profile = self.data.profile
	self.global = self.data.global

	-- backwards compatibility.
	self.db = self.data

	-- local references
	P = self.data.profile
	G = self.data.global

	self:RegisterChatCommand("skada", slash_command, true) -- force flag set
	self.data.RegisterCallback(self, "OnProfileChanged", Private.ReloadSettings)
	self.data.RegisterCallback(self, "OnProfileCopied", Private.ReloadSettings)
	self.data.RegisterCallback(self, "OnProfileReset", Private.ReloadSettings)

	Private.InitOptions()
	Private.RegisterMedias()
	Private.RegisterClasses()
	Private.RegisterSchools()
	Private.RegisterToast()
	self:RegisterComms(not P.syncoff)

	-- fix things and remove others
	P.setstokeep = min(50, max(0, P.setstokeep or 0))
	P.setslimit = min(50, max(0, P.setslimit or 0))
	P.timemesure = min(2, max(1, P.timemesure or 0))
	P.totalflag = P.totalflag or 0x10
	G.version, G.revision, G.inCombat = nil, nil, nil

	-- sets limit
	self.maxsets = P.setstokeep + P.setslimit
	self.maxmeme = min(60, max(30, self.maxsets + 10))

	-- update references
	classcolors = self.classcolors

	-- assign times before loading modules.
	self._Time = GetTime()
	self._time = time()

	-- early loading of modules
	self:LoadModules()
end

function Skada:SetupStorage()
	self.sets = self.sets or _G.SkadaCharDB
end

function Skada:OnEnable()
	self:RegisterEvent("PLAYER_ENTERING_WORLD")
	self:RegisterEvent("PLAYER_LEAVING_WORLD")
	self:RegisterEvent("PLAYER_REGEN_DISABLED")
	self:RegisterEvent("ZONE_CHANGED_NEW_AREA", "CheckZone")
	self:RegisterBucketEvent("UNIT_PET", 0.2)
	self:RegisterBucketEvent("UNIT_NAME_UPDATE", 0.2)
	self:RegisterBucketEvent("UNIT_ENTERED_VEHICLE", 0.1, "CheckVehicle")
	self:RegisterBucketEvent("UNIT_EXITED_VEHICLE", 0.1, "CheckVehicle")
	self:RegisterBucketEvent("PARTY_MEMBERS_CHANGED", 0.2, "UpdateRoster")
	self:RegisterBucketEvent("RAID_ROSTER_UPDATE", 0.2, "UpdateRoster")
	StartWatching(self)

	-- late loading of modules
	self:LoadModules(true)

	if _G.BigWigs then
		self:RegisterMessage("BigWigs_Message", "BigWigs")
		self.bossmod = "BigWigs"
	elseif _G.DBM and _G.DBM.EndCombat then
		self:SecureHook(_G.DBM, "EndCombat", "DBM")
		self.bossmod = "DBM"
	elseif self.bossmod then
		self.bossmod = nil
	end

	self:SetupStorage()

	-- deprecated table structure.
	if self.sets.version or self.sets.sets then
		self.sets.sets, self.sets.version = nil, nil
		self:Debug("Fixed deprecated table structure!")
	end

	Private.ReloadSettings()
	Private.SetupDebugLog()
	self.__memory_timer = self:ScheduleTimer("CheckMemory", 3)
	self.__garbage_timer = self:ScheduleTimer("CleanGarbage", 4)

	-- delayed: a popup fired straight from OnEnable lands before the UI is
	-- ready for it and other addons are still loading their own dialogs.
	self:ScheduleTimer("OfferRecommendedSettings", 5)
end

-- called on boss defeat
local function BossDefeated()
	if bossdefeat_timer then
		Skada:CancelTimer(bossdefeat_timer, true)
		bossdefeat_timer = nil
	end

	local set = Skada.current
	if not set or set.success then return end

	set.success = true
	if Skada.debuglog_on then set.success_src = "death" end

	-- phase segments.
	if Skada.tempsets then
		for i = 1, #Skada.tempsets do
			local s = Skada.tempsets[i]
			if s and not s.success then
				s.success = true
			end
		end
	end

	Skada:Debug("\124cffffbb00COMBAT_BOSS_DEFEATED\124r: Skada")
	Skada:LogDebug("boss", "defeated %s (gotboss=%s), smartstop=%s", tostring(set.mobname),
		tostring(set.gotboss), tostring(P.smartstop))
	Skada:SendMessage("COMBAT_BOSS_DEFEATED", set)
	Skada:SmartStop(set)
end

-------------------------------------------------------------------------------
-- Getters & Iterators

function Skada:GetWindows()
	return windows
end

function Skada:GetModes()
	return modes
end

function Skada:GetFeeds()
	return feeds
end

function Skada:GetSet(id, unbound)
	if id == "current" then
		local set = self.current or self.last or self.sets[1]
		return unbound and set or setPrototype:Bind(set)
	elseif id == "total" then
		return unbound and self.total or setPrototype:Bind(self.total)
	elseif type(id) == "number" then
		local set = self.sets[id]
		return unbound and set or setPrototype:Bind(set)
	end

	for i = 1, #self.sets do
		local set = self.sets[i]
		if set and (tostring(set.starttime) == id or set.name == id) then
			return unbound and set or setPrototype:Bind(set)
		end
	end
end

-------------------------------------------------------------------------------

-- true if a tracked pet/guardian is still generating combat log activity.
-- IsGroupInCombat only walks unit ids, and guardians own none, so a segment
-- fed purely by guardian damage would be ended while the pet is still hitting.
-- this deliberately does not read Skada._Time: that one is refreshed by every
-- tracked event, so it would hold the segment open for as long as anything at
-- all is happening, and whole instance runs would end up in a single segment.
local PET_COMBAT_GRACE = 3 -- seconds of silence before we let the segment end
local function pets_in_combat()
	if not pet_activity then return false end
	return (GetTime() - pet_activity) < PET_COMBAT_GRACE
end

-- never initially registered.
function Skada:PLAYER_REGEN_ENABLED()
	self:UnregisterEvent("PLAYER_REGEN_ENABLED")
	if not self.current then return end

	-- we make sure to end the segment only if:
	-- 	1. the segment was previously stopped.
	-- 	2. the player and the group aren't in combat
	if self.current.stopped or (not InCombatLockdown() and not IsGroupInCombat() and not pets_in_combat()) then
		self:Debug("\124cffffbb00EndSegment\124r: PLAYER_REGEN_ENABLED")
		self:LogDebug("segment", "PLAYER_REGEN_ENABLED ends the segment (stopped=%s)", tostring(self.current.stopped))
		combat_end()
	end
end

function Skada:PLAYER_REGEN_DISABLED()
	if not self.disabled and not self.current then
		self:Debug("\124cffffbb00StartCombat\124r: PLAYER_REGEN_DISABLED")
		combat_start()
	end
end

function Skada:NewSegment()
	if self.current then
		self:LogDebug("segment", "a new segment was asked for, ending the current one")
		combat_end()
		combat_start()
	end
end

function Skada:NewPhase()
	if not self.current then return end
	self.tempsets = self.tempsets or new()

	local set = create_set(L["Current"])
	set.mobname = self.current.mobname
	set.gotboss = self.current.gotboss
	set.started = self.current.started
	set.phase = 2 + #self.tempsets

	self.tempsets[#self.tempsets + 1] = set

	self:Printf(L["\124cffffbb00%s\124r - \124cff00ff00Phase %s\124r started."], set.mobname or L["Unknown"], set.phase)
end

-- gotboss is normally the boss creature id, but a fight with no entry in
-- fight_to_boss (Mimiron) yields a bare true, so the id has to be recovered
-- from the actors instead. checked only once a segment ends.
local function is_undying_boss(set)
	local never_dies = Skada.boss_never_dies
	if not never_dies then return false end
	if never_dies[set.gotboss] then return true end

	-- gotboss is true rather than an id: match the enemies we logged instead.
	if set.gotboss ~= true then return false end
	for _, actor in pairs(set.actors or Skada.dummyTable) do
		if actor.enemy and actor.id and never_dies[GetCreatureId(actor.id)] then
			return true
		end
	end
	return false
end

-- such a fight leaves its adds standing: the gunship's crew is still aboard
-- after the kill, and a straggler shot then opened a second boss segment that
-- the never-dies rule promptly counted as another win (ICC, 2026-10-02).
local function won_just_now(name)
	local last = Skada.last
	if not last or not last.success or last.mobname ~= name or not last.endtime then
		return false
	end
	return (time() - last.endtime) < 60 and is_undying_boss(last)
end

local function group_mostly_up()
	local alive, total = 0, 0
	for unit in Skada.UnitIterator(true) do
		total = total + 1
		if not UnitIsDeadOrGhost(unit) then
			alive = alive + 1
		end
	end
	return alive * 2 > total, alive, total
end

-- curtime lets the caller date the end to when combat actually stopped, which
-- is earlier than now whenever we waited out a grace period.
function combat_end(curtime)
	if not Skada.current then return end

	-- a boss that never dies as a unit (see boss_never_dies) leaves no UNIT_DIED
	-- to key on, so only the boss mod can call the kill, and DBM on 3.3.5 reports
	-- these late or as a wipe outright. the kill was then saved as a failed pull.
	-- walking out of the fight with most of the group still standing is the kill:
	-- a wipe can leave a few survivors who drop combat once the boss resets, and a
	-- Hodir wipe was saved as a kill that way (Ulduar, 2026-10-14). autostop is not
	-- involved, so this holds whether or not the user enabled it.
	-- the group has to be out of combat as well: a raider who dies and releases
	-- ends the segment while the rest still fight on, and two Thorim wipes were
	-- saved as kills that way (Ulduar, 2026-10-07).
	if not Skada.current.success and Skada.current.gotboss
		and not IsGroupInCombat() and is_undying_boss(Skada.current) then
		local up, alive, total = group_mostly_up()
		if up then
			Skada.current.success = true
			if Skada.debuglog_on then Skada.current.success_src = "never-dies" end
			Skada:LogDebug("boss", "%s does not die as a unit and the group is still up (%d of %d alive), counting it as a kill",
				tostring(Skada.current.mobname), alive, total)
		else
			Skada:LogDebug("boss", "%s does not die as a unit but only %d of %d are alive, left as a wipe",
				tostring(Skada.current.mobname), alive, total)
		end
	end

	if Skada.debuglog_on then
		local set, count, names = Skada.current, 0, {}
		-- set.time is only filled in by process_set, so a segment that is still
		-- running would log a flat 0 here.
		local elapsed = (set.time and set.time > 0) and set.time
			or (set.starttime and (time() - set.starttime)) or 0
		for name, actor in pairs(set.actors or Skada.dummyTable) do
			count = count + 1
			if count <= 40 then
				names[#names + 1] = format("%s(%s%s d=%s h=%s)", tostring(name), tostring(actor.class),
					actor.enemy and ",enemy" or "", tostring(actor.damage), tostring(actor.heal))
			end
		end
		Skada:LogDebug("segment", "ending %s: time=%s gotboss=%s success=%s (source=%s) stopped=%s type=%s damage=%s heal=%s actors=%d",
			tostring(set.mobname), tostring(elapsed), tostring(set.gotboss), tostring(set.success),
			tostring(set.success_src or "none"),
			tostring(set.stopped), tostring(set.type), tostring(set.damage), tostring(set.heal), count)
		if pending_kills and not set.success then
			Skada:LogDebug("segment", "  unresolved pending kills: %s", pending_kills_str())
		end
		Skada:LogDebug("segment", "  actors: %s", table.concat(names, ", "))
		Skada:LogDebug("segment", "  ticks=%d of which lockdown=%d groupInCombat=%d petsInCombat=%d petsAlone=%d staleCombat=%d petFriendly=%d",
			tick_stats.ticks, tick_stats.lockdown, tick_stats.group, tick_stats.pets,
			tick_stats.pets_only, tick_stats.stale, tick_stats.pet_friendly)
		if tick_stats.pets_only > 0 then
			Skada:LogDebug("segment", "  last pet event that held it: %s", pet_holder_str())
		end
		if dropped_events > 0 or stopped_since then
			Skada:LogDebug("segment", "  dropped %d combat log events over %.1f s while the segment was stopped",
				dropped_events, stopped_seconds())
		end
		if cleu_kicks > 0 then
			Skada:LogDebug("segment", "  the combat log went silent in combat and was cleared %d time(s)", cleu_kicks)
		end
	end

	Private.ClearTempUnits()
	wipe(GetCreatureId) -- wipe cached creature IDs

	-- trigger events.
	curtime = curtime or time()
	if curtime < Skada.current.starttime then
		curtime = time() -- never date a segment before it began
	end
	Skada:SendMessage("COMBAT_PLAYER_LEAVE", Skada.current, curtime)
	if Skada.current.gotboss then
		Skada:SendMessage("COMBAT_ENCOUNTER_END", Skada.current, curtime)
		Skada:ClearFirstHit()
	elseif Skada.current.type == "pvp" then
		Skada:SendMessage("COMBAT_PVP_END", nil, Skada.insType)
	end

	-- work out why a segment would be dropped while we can still read it:
	-- process_set recycles it, and one line naming three possible reasons is
	-- no better than no line at all.
	local drop_reason
	if Skada.debuglog_on then
		local set = Skada.current
		if P.onlykeepbosses and not set.gotboss then
			drop_reason = "no boss and onlykeepbosses is on"
		elseif set.mobname == nil then
			drop_reason = "no mobname"
		elseif not P.inCombat and curtime - set.starttime < (P.minsetlength or 5) then
			drop_reason = format("shorter than minsetlength=%s (%d s)",
				tostring(P.minsetlength), curtime - set.starttime)
		end
	end

	-- process segment; nil means it was discarded and recycled,
	-- so nothing below may touch Skada.current again.
	local last_set = process_set(Skada.current, curtime)

	if Skada.debuglog_on then
		-- onlykeepbosses hands a trash segment back without storing it,
		-- so only the head of Skada.sets was really saved.
		if last_set and Skada.sets[1] == last_set then
			Skada:LogDebug("segment", "  saved as \"%s\" time=%s keep=%s", tostring(last_set.name),
				tostring(last_set.time), tostring(last_set.keep))
		elseif last_set then
			Skada:LogDebug("segment", "  not kept: %s", drop_reason or "unknown")
		else
			Skada:LogDebug("segment", "  discarded: %s", drop_reason or "unknown")
		end
	end

	-- process phase segments
	if Skada.tempsets then
		local setname = last_set and last_set.name
		for i = 1, #Skada.tempsets do
			local set = Skada.tempsets[i]
			process_set(set, curtime, setname)
		end
		Skada.tempsets = del(Skada.tempsets)
	end

	-- clear total semgnt
	if P.totalidc then
		for i = 1, #modes do
			local mode = modes[i]
			if mode and mode.SetComplete then
				mode:SetComplete(Skada.total)
			end
		end
	end

	-- remove players ".last" key from total segment.
	local actors = Skada.total and Skada.total.actors
	if actors then
		for _, actor in pairs(actors) do
			if actor.last then
				actor.last = nil
			end
		end
	end

	if last_set and last_set.time and (P.inCombat or last_set.time >= P.minsetlength) then
		Skada.total.time = (Skada.total.time or 0) + last_set.time
	end

	Skada.last = last_set
	Skada.current = nil
	Skada.inCombat = false
	_targets = del(_targets)

	clean_sets()
	wipe(vehicles)

	Skada:SetModes()

	if update_timer then
		Skada:CancelTimer(update_timer, true)
		update_timer = nil
	end

	if tick_timer then
		Skada:CancelTimer(tick_timer, true)
		tick_timer = nil
	end

	if toggle_timer then
		Skada:CancelTimer(toggle_timer, true)
		toggle_timer = nil
	end

	Skada._Time = GetTime()
	Skada._time = time()
	pet_activity = nil
	last_combat_end = Skada._Time
	pending_kills, pending_any = del(pending_kills), false
	roster_dead = del(roster_dead)
end

-- auto is set by the callers that stop a segment on their own (smart stop after
-- a boss dies, autostop on a wipe): those close on a timer, see AUTOSTOP_CLOSE.
-- a stop the user asked for has no deadline and waits for ResumeSegment.
function Skada:StopSegment(msg, phase, auto)
	local curtime = self.current and time()
	if not curtime then return end

	-- stop phase segment?
	if phase then
		phase = self.tempsets and (tonumber(phase) or #self.tempsets)
		local set = phase and self.tempsets[phase]
		if set and not set.stopped then
			set.stopped = true
			set.endtime = curtime
			set.time = max(1, set.endtime - set.starttime)
			self:Printf(L["\124cffffbb00%s\124r - \124cff00ff00Phase %s\124r stopped."], set.mobname or L["Unknown"], set.phase)
		end
		return
	end

	if self.current.stopped then return end

	-- stop current segment?
	self.current.stopped = true
	self.current.endtime = curtime
	self.current.time = max(1, self.current.endtime - self.current.starttime)

	-- stop phase segments?
	if self.tempsets then
		for i = 1, #self.tempsets do
			local set = self.tempsets[i]
			if set and not set.stopped then
				set.stopped = true
				set.endtime = curtime
				set.time = max(1, set.endtime - set.starttime)
			end
		end
	end

	stopped_since = stopped_since or GetTime()
	autostop_deadline = auto and (GetTime() + autostop_close()) or nil

	self:Print(msg or L["Segment Stopped."])
	self:LogDebug("segment", "stopped: %s (mobname=%s time=%s auto=%s)", tostring(msg or L["Segment Stopped."]),
		tostring(self.current.mobname), tostring(self.current.time), auto and "yes" or "no")
	self:RegisterEvent("PLAYER_REGEN_ENABLED")
end

function Skada:ResumeSegment(msg, index)
	if not self.current then return end

	-- resume phase segment?
	if index then
		index = self.tempsets and (tonumber(index) or #self.tempsets)
		local set = index and self.tempsets[index]
		if set and set.stopped then
			set.stopped = nil
			set.endtime = nil
			set.time = 0
			self:Printf(L["\124cffffbb00%s\124r - \124cff00ff00Phase %s\124r resumed."], set.mobname or L["Unknown"], set.phase)
		end
		return
	end
	if not self.current.stopped then return end

	-- resume current segment?
	self.current.stopped = nil
	self.current.endtime = nil
	self.current.time = 0

	-- resume phase segments?
	if self.tempsets then
		for i = 1, #self.tempsets do
			local set = self.tempsets[i]
			if set and set.stopped then
				set.stopped = nil
				set.endtime = nil
				set.time = 0
			end
		end
	end

	if stopped_since then
		dropped_time = dropped_time + (GetTime() - stopped_since)
		stopped_since = nil
	end
	autostop_deadline = nil

	self:Print(msg or L["Segment Resumed."])
	self:LogDebug("segment", "resumed: %s (%d events dropped over %.1f s so far)",
		tostring(msg or L["Segment Resumed."]), dropped_events, dropped_time)
end

function Skada:SetModes()
	if self.modes_set then return end
	self.modes_set = true

	-- windows pinned to a saved segment were already moved along when it was
	-- inserted (see shift_window_sets). moving them here as well used to go
	-- wrong both ways: smart stop lands here before anything is inserted, and
	-- the modes_set gate then skipped the call that came after the insert.
	for i = 1, #windows do
		local win = windows[i]
		if win then
			win:Wipe()
			Skada.changed = true

			if win.db.wipemode ~= "" and IsGroupDead() then
				restore_window_view(win, "current", win.db.wipemode)
			elseif win.db.returnaftercombat and win.restore_mode and win.restore_set then
				if win.restore_set ~= win.selectedset or win.restore_mode ~= win.selectedmode then
					restore_window_view(win, win.restore_set, win.restore_mode)
					win.restore_mode, win.restore_set = nil, nil
				end
			end

			win:Toggle()
		end
	end

	Skada:UpdateDisplay(true)
end

-------------------------------------------------------------------------------

do
	local tentative, tentative_set, tentative_timer
	local death_counter, starting_members = 0, 0

	-- Edit Skada\Core\Tables.lua
	local ignored_events = Skada.ignored_events
	local trigger_events = Skada.trigger_events

	-- events used to count spell casts.
	local spellcast_events = {
		SPELL_CAST_START = true,
		SPELL_CAST_SUCCESS = true
	}

	-- events used to trigger deaths
	local death_events = {
		UNIT_DIED = true,
		UNIT_DESTROYED = true,
		UNIT_DISSIPATES = true
	}

	-- list of registered combat log event functions.
	local combatlog_events = {}

	-- register a func to cleu event(s).
	function Skada:RegisterForCL(func, flags, ...)
		if type(func) ~= "function" then return end
		flags = flags or self.dummyTable -- allow empty flags

		local index = 1
		local event = select(index, ...)
		while event do
			combatlog_events[event] = combatlog_events[event] or {}
			combatlog_events[event][func] = flags

			index = index + 1
			event = select(index, ...)
		end
	end

	-- unregisters a func from cleu event(s)
	function Skada:UnregisterFromCL(func)
		if type(func) ~= "function" then return end
		for _, funcs in pairs(combatlog_events) do
			if funcs[func] then
				funcs[func] = nil
				break
			end
		end
	end

	local function combat_tick()
		Skada._time = time()
		if Skada.disabled or not Skada.current then return end

		local lockdown = InCombatLockdown()
		local group = IsGroupInCombat()
		local pets = pets_in_combat()

		tick_stats.ticks = tick_stats.ticks + 1
		if lockdown then tick_stats.lockdown = tick_stats.lockdown + 1 end
		if group then tick_stats.group = tick_stats.group + 1 end
		if pets then tick_stats.pets = tick_stats.pets + 1 end

		check_combat_log(lockdown)

		-- pvp and arena segments are ended by their own events
		if Skada.insType == "pvp" or Skada.insType == "arena" then return end

		-- a segment frozen by smart stop or autostop records nothing, so close
		-- it on its own deadline. waiting for the group to leave combat used to
		-- swallow the next boss whole when the raid pulled without a break.
		if autostop_deadline and Skada.current.stopped and GetTime() >= autostop_deadline then
			autostop_deadline = nil
			Skada:Debug("\124cffffbb00EndSegment\124r: Stopped Segment")
			Skada:LogDebug("segment", "closing the stopped segment %d s after it was stopped (lockdown=%s groupInCombat=%s petsInCombat=%s)",
				autostop_close(), tostring(lockdown), tostring(group), tostring(pets))
			combat_end()
			return
		end

		-- stuck combat flag: trust the combat log going quiet instead
		local timeout = combat_idle_timeout()
		local idle = Skada._Time and (GetTime() - Skada._Time) or 0
		if timeout and not lockdown and idle >= timeout then
			tick_stats.stale = tick_stats.stale + 1
			Skada:Debug("\124cffffbb00EndSegment\124r: Combat Log Idle")
			Skada:LogDebug("segment", "combat log quiet for %d s, ending the segment (groupInCombat=%s petsInCombat=%s)",
				floor(idle), tostring(group), tostring(pets))
			combat_end(Skada._time - floor(idle))
			return
		end

		if lockdown or group or pets then
			-- the pet grace alone is holding this segment open
			if pets and not lockdown and not group then
				tick_stats.pets_only = tick_stats.pets_only + 1
				if not pets_holding and Skada.debuglog_on then
					Skada:LogDebug("segment", "only pets hold the segment now, last pet event: %s", pet_holder_str())
				end
				pets_holding = true
			else
				pets_holding = nil
			end
			if not lockdown and group and Skada.debuglog_on then
				Private.LogDebugCombatHolders(tick_stats.ticks)
			end
			out_of_combat_since = nil
			return
		end

		-- wait out the grace before calling it, and date the end to the moment
		-- combat actually stopped rather than to the end of the grace.
		out_of_combat_since = out_of_combat_since or Skada._time
		if Skada._time - out_of_combat_since < combat_end_grace() then return end

		Skada:Debug("\124cffffbb00EndSegment\124r: Combat Tick")
		Skada:LogDebug("segment", "combat tick ends the segment after %d s out of combat: lockdown=%s groupInCombat=%s petsInCombat=%s insType=%s",
			Skada._time - out_of_combat_since, tostring(lockdown), tostring(group), tostring(pets), tostring(Skada.insType))
		combat_end(out_of_combat_since)
	end

	function combat_start()
		Skada._time = time()

		death_counter = 0
		starting_members = GetNumGroupMembers()

		if tentative_timer then
			Skada:CancelTimer(tentative_timer, true)
			tentative_timer = nil
		end

		if update_timer then
			Skada:Debug("\124cffffbb00EndSegment\124r: StartCombat")
			Skada:LogDebug("segment", "combat started with a segment still running, ending it")
			combat_end()
		end

		if Skada.current == nil then
			Skada:Debug("\124cffffbb00StartCombat\124r: Segment Created!")
			Skada.current = create_set(L["Current"], tentative_set)
			log_segment_gap("combat_start")
			Skada:LogDebug("segment", "created (reused tentative=%s) members=%s zone=%s diff=%s",
				tostring(tentative_set ~= nil), tostring(starting_members),
				tostring(Skada.insType), tostring(Skada.insDiff))
		end
		tentative_set = nil
		reset_tick_stats()
		Skada:LogDebugResetTrace()

		if Skada.total == nil then
			Skada.total = create_set(L["Total"], Skada.sets[0])
			Skada.sets[0] = Skada.total
		end

		-- not yet flagged as started?
		if not Skada.current.started then
			Skada.current.started = true
			local t = Skada.LastEvent
			Skada:ScanGroupBuffs(t and t.timestamp)
			Skada:SendMessage("COMBAT_PLAYER_ENTER", Skada.current, t)
		end

		Skada.inCombat = true
		Skada:Wipe()

		for i = 1, #windows do
			local win = windows[i]
			local db = win and win.db
			if db then
				-- combat mode switch
				local mymode = find_mode(db.modeincombat)
				if mymode then
					if db.returnaftercombat then
						if win.selectedset then
							win.restore_set = win.selectedset
						end
						if win.selectedmode then
							win.restore_mode = win.selectedmode.moduleName
						end
					end

					win.selectedset = "current"
				else
					mymode = find_mode(db.mode)
				end

				if mymode then
					win:DisplayMode(mymode)
				end

				-- combat switch to current
				if db.autocurrent and win.selectedset ~= "current" then
					win:SetSelectedSet("current")
				end
			end

			if win and not P.tentativecombatstart then
				win:Toggle()
			end
		end

		Skada:UpdateDisplay(true)

		if update_timer then
			Skada:CancelTimer(update_timer, true)
			update_timer = nil
		end
		update_timer = Skada:ScheduleRepeatingTimer("UpdateDisplay", P.updatefrequency or 0.5)

		if tick_timer then
			Skada:CancelTimer(tick_timer, true)
			tick_timer = nil
		end
		tick_timer = Skada:ScheduleRepeatingTimer(combat_tick, 1)

		if P.tentativecombatstart then
			if toggle_timer then
				Skada:CancelTimer(toggle_timer, true)
				toggle_timer = nil
			end
			toggle_timer = Skada:ScheduleTimer("Toggle", 0.1)
		elseif toggle_timer then
			Skada:CancelTimer(toggle_timer, true)
			toggle_timer = nil
		end
	end

	local bit_band = bit.band
	local GetInstanceInfo = GetInstanceInfo
	local GetBattlefieldArenaFaction = GetBattlefieldArenaFaction
	local BITMASK_CONTROL_PLAYER = COMBATLOG_OBJECT_CONTROL_PLAYER or 0x00000100
	local BITMASK_FOE = (COMBATLOG_OBJECT_REACTION_HOSTILE or 0x00000040) + (COMBATLOG_OBJECT_REACTION_NEUTRAL or 0x00000020)

	local function check_boss_fight(set, t, src_is_interesting, dst_is_interesting)
		-- set mobname
		if not set.mobname then
			if Skada.insType == "pvp" or Skada.insType == "arena" then
				set.type = Skada.insType
				set.gotboss = false -- skip boss check
				set.mobname = GetInstanceInfo()
				set.faction = GetBattlefieldArenaFaction()
				if set.type == "arena" then
					Skada:SendMessage("COMBAT_ARENA_START", set, set.mobname)
				end
			-- only a hit names the segment. players outside the raid log as
			-- neutral, and their buffs falling off raiders used to name a boss
			-- pull after one of them and mark it pvp, which switched the boss
			-- check off for the whole fight (Ruby Sanctum, 2026-09-28:
			-- Baltharus and Saviana lost as trash).
			elseif trigger_events[t.event] and src_is_interesting and not t:DestIsFriendly() then
				set.mobname = t.dstName
				if bit_band(t.dstFlags or 0, BITMASK_CONTROL_PLAYER) ~= 0 then
					set.type = "pvp"
					set.gotboss = false
					Skada:SendMessage("COMBAT_PVP_START", "pvp", Skada.insType)
				end
			elseif trigger_events[t.event] and dst_is_interesting and not t:SourceIsFriendly() then
				set.mobname = t.srcName
				if bit_band(t.srcFlags or 0, BITMASK_CONTROL_PLAYER) ~= 0 then
					set.type = "pvp"
					set.gotboss = false
					Skada:SendMessage("COMBAT_PVP_START", "pvp", Skada.insType)
				end
			end
		end

		-- set type
		if not set.type then
			if Skada.insType == nil then Skada:CheckZone() end
			set.type = (Skada.insType == "none" and IsInGroup()) and "group" or Skada.insType
			set.diff = (set.type == "party" or set.type == "raid") and Skada.insDiff
		end

		-- don't go further for arena/pvp
		if set.type == "pvp" or set.type == "arena" then
			return
		end

		-- a second boss pulled inside a boss segment that never ended. the
		-- gunship battle is the case that needs this: it is won by sinking a
		-- ship, so nothing dies and the segment runs on until the group leaves
		-- combat, swallowing the next boss whole.
		if set.gotboss and trigger_events[t.event] and src_is_interesting
			and not t:DestIsFriendly() and (not _targets or not _targets[t.dstName]) then
			local split = boss_split_time()
			if split and not set.stopped and set.starttime and (time() - set.starttime) >= split then
				local isboss, bossid, bossname = Skada:IsEncounter(t.dstGUID, t.dstName)
				-- both have to differ: the id alone changes between the
				-- creatures of one multi-boss fight, and the name alone is the
				-- mob's own whenever the fight has no creature_to_fight entry.
				-- an add of this fight still matches on one or the other.
				if isboss and bossid ~= set.gotboss and bossname ~= set.mobname then
					Skada:LogDebug("segment", "%s pulled inside the %s segment, splitting",
						tostring(bossname or t.dstName), tostring(set.mobname))
					combat_end()
					return -- the next event opens a fresh segment for the boss
				end
				-- not a new fight: cache it so this runs once per target
				_targets = _targets or new()
				_targets[t.dstName] = true
			end
		end

		-- boss already detected?
		if set.gotboss then
			-- boss defeated event. this runs even with DBM/BigWigs around:
			-- they match the boss by name, which fails on renamed or custom
			-- creatures, while this goes by creature id. whichever fires
			-- first wins, the other one bails out on set.success.
			if death_events[t.event] then
				local id = GetCreatureId(t.dstGUID)
				local defeated = false

				if pending_kills then -- a multi-creature fight
					if pending_kills[id] then
						pending_kills[id] = nil
						defeated = pending_any or not next(pending_kills)
						if defeated then
							pending_kills = del(pending_kills)
						end
						Skada:LogDebug("boss", "%s died (%s), fight over=%s", tostring(t.dstName), tostring(id), tostring(defeated))
					end
				else
					defeated = (set.gotboss == id) or roster_defeated(set, id, t.dstGUID)
				end

				if defeated then
					bossdefeat_timer = bossdefeat_timer or Skada:ScheduleTimer(BossDefeated, 0.1)
					Skada:LogDebug("boss", "defeat scheduled for %s (%s)", tostring(set.mobname), tostring(id))
				elseif Skada.debuglog_on and id then
					Skada:LogDebugOnce("death:" .. id, "boss", "death of %s (%s) does not end %s (gotboss=%s)",
						tostring(t.dstName), tostring(id), tostring(set.mobname), tostring(set.gotboss))
				end
			end
			return
		end

		-- marking set as boss fights relies only on src_is_interesting
		-- _targets caches the names already ruled out, so every distinct
		-- target is run through IsEncounter exactly once, whatever the order.
		if trigger_events[t.event] and src_is_interesting and not t:DestIsFriendly() then
			if not _targets or not _targets[t.dstName] then
				local isboss, bossid, bossname = Skada:IsEncounter(t.dstGUID, t.dstName)
				if isboss and won_just_now(bossname or t.dstName) then
					Skada:LogDebug("boss", "%s was won %d s ago, %s is a straggler",
						tostring(bossname), time() - Skada.last.endtime, tostring(t.dstName))
					isboss = false
				end
				if isboss then -- found?
					-- gotboss == false means this segment already ruled a target
					-- out, so it started on something that is not this fight.
					-- hand the boss a segment of its own rather than let it
					-- adopt all that trash.
					local split = boss_split_time()
					if split and set.gotboss == false and not set.stopped and set.starttime then
						local elapsed = time() - set.starttime
						if elapsed >= split then
							Skada:LogDebug("segment", "%s pulled %d s into a segment that is not its fight, splitting",
								tostring(bossname or t.dstName), elapsed)
							combat_end()
							return -- the next event opens a fresh segment for the boss
						end
					end

					set.mobname = bossname or set.mobname or t.dstName
					set.gotboss = bossid or true
					track_fight_kills(set.mobname)
					Skada:SendMessage("COMBAT_ENCOUNTER_START", set)
					Skada:PrintFirstHit()
					_targets = del(_targets)
					if P.debug then Skada:Debug(format("\124cffffbb00Boss Check\124r: %s (%s) - match, gotboss=%s", t.dstName or "?", GetCreatureId(t.dstGUID) or 0, tostring(set.gotboss))) end
					if Skada.debuglog_on then
						-- how far into the segment the pull happened: everything
						-- before it is trash the boss segment ends up counting,
						-- and it is routinely half the segment.
						Skada:LogDebug("boss", "detected %s from %s (%s) at +%d s of the segment, gotboss=%s, pending kills=%s",
							tostring(set.mobname), tostring(t.dstName), tostring(GetCreatureId(t.dstGUID)),
							set.starttime and (time() - set.starttime) or 0,
							tostring(set.gotboss), pending_kills_str())
					end
				else
					_targets = _targets or new()
					_targets[t.dstName] = true
					set.gotboss = false
					if P.debug then Skada:Debug(format("\124cffffbb00Boss Check\124r: %s (%s) - no match", t.dstName or "?", GetCreatureId(t.dstGUID) or 0)) end
					if Skada.debuglog_on then
						local id = GetCreatureId(t.dstGUID)
						Skada:LogDebug("boss", "no match for %s (%s)%s", tostring(t.dstName), tostring(id),
							Skada.creature_to_trash[id] and " [excluded: mini-boss]" or "")
					end
				end
			end
		end
	end

	local function check_autostop(set, event, src_is_interesting_nopets)
		if event == "UNIT_DIED" and src_is_interesting_nopets then
			death_counter = death_counter + 1
			-- If we reached the treshold for stopping the segment, do so.
			if death_counter >= starting_members * 0.5 and not set.stopped then
				Skada:SendMessage("COMBAT_PLAYER_WIPE", set)
				Skada:StopSegment(L["Stopping for wipe."], nil, true)
			end
		elseif event == "SPELL_RESURRECT" and src_is_interesting_nopets then
			death_counter = death_counter - 1
		end
	end

	local function check_cached_names(t)
		t.srcName = t.srcName and t.srcGUID and guidToName[t.srcGUID] or t.srcName
		t.dstName = t.dstName and t.dstGUID and guidToName[t.dstGUID] or t.dstName
	end

	local function tentative_handler()
		Skada:LogDebug("segment", "tentative segment dropped, the next combat event reuses it")
		tentative_set = Skada.current
		Skada.current = nil
		tentative = nil
		if tentative_timer then
			Skada:CancelTimer(tentative_timer, true)
			tentative_timer = nil
		end
	end

	local GetTempUnit = Private.GetTempUnit
	local src_is_interesting = false
	local dst_is_interesting = false

	function Skada:OnCombatEvent(t)
		-- SPELL_CREATE is ignored below, and a trap goes down before the pull
		snake_trap_placed(t)

		-- ignored combat event?
		if (not t.event or ignored_events[t.event]) and not (spellcast_events[t.event] and self.current) then return end

		src_is_interesting = false
		dst_is_interesting = false

		if not self.current and trigger_events[t.event] and t.srcName and t.dstName and t.srcGUID ~= t.dstGUID then
			src_is_interesting = t:SourceInGroup() or t:SourceIsPet(true)

			if t.event ~= "SPELL_PERIODIC_DAMAGE" then
				dst_is_interesting = t:DestInGroup() or t:DestIsPet(true)
			end

			if src_is_interesting or dst_is_interesting then
				self.current = create_set(L["Current"], tentative_set)
				log_segment_gap("combat log", t)
				reset_tick_stats()
				self.total = self.total or create_set(L["Total"])

				if tentative_timer then
					self:CancelTimer(tentative_timer, true)
					tentative_timer = nil
				end

				tentative_timer = self:ScheduleTimer(tentative_handler, 1)
				tentative = P.tentativecombatstart and 4 or 0

				check_boss_fight(self.current, t, src_is_interesting, dst_is_interesting)
			end
		end

		-- pet summons. the source may be a known guardian itself, since a
		-- shaman's chain is player > totem > elemental.
		if t.event == "SPELL_SUMMON" and (t:SourceInGroup() or guidToOwner[t.srcGUID]) and t:DestIsPet() then
			summon_pet(t.dstGUID, t.srcGUID)
		elseif t.event == "SPELL_SUMMON" and t:DestIsPet() then
			local hunter = snake_trap_owner(t)
			if hunter then
				summon_pet(t.dstGUID, hunter)
			end
		-- pet died?
		elseif death_events[t.event] and guidToOwner[t.dstGUID] then
			dismiss_pet(t.dstGUID, 1)
		end

		-- current segment not created?
		if not self.current then return end

		-- autostop on wipe enabled?
		if P.autostop and (t.event == "UNIT_DIED" or t.event == "SPELL_RESURRECT") then
			check_autostop(self.current, t.event, t:SourceInGroup(true))
		end

		-- stopped or invalid events?
		if self.current.stopped then
			-- count only what we would have tracked, so the number says how much
			-- of the fight the stop really cost us.
			if combatlog_events[t.event] then
				dropped_events = dropped_events + 1
			end
			return
		elseif not combatlog_events[t.event] then
			return
		end

		self._Time = GetTime()

		-- only pet/guardian activity may keep the segment alive, see
		-- pets_in_combat above. a pet acting on itself is not a fight: hunter
		-- pet buffs (Bloodthirsty heals and energizes once a second, Frenzy,
		-- Rabid Power) keep ticking long after the target is dead, and used to
		-- pad every solo trash segment with the whole duration of those auras.
		-- a real fight always has a second party, and that party is a foe:
		-- totems and pets heal and buff the raid for a minute or more after a
		-- kill, and used to keep a near empty segment open behind every boss
		-- (ICC, 2026-09-25: 50 to 76 s each, held by pets alone). so the other side
		-- must be hostile or neutral, which also rules out the pet itself.
		if (guidToOwner[t.srcGUID] and bit_band(t.dstFlags or 0, BITMASK_FOE) ~= 0)
		or (guidToOwner[t.dstGUID] and bit_band(t.srcFlags or 0, BITMASK_FOE) ~= 0) then
			pet_activity = self._Time
			if self.debuglog_on then
				pet_holder.event, pet_holder.src, pet_holder.dst = t.event, t.srcName, t.dstName
				pet_holder.spell, pet_holder.at = t.spellname or t.spellid, self._Time
			end
		elseif guidToOwner[t.srcGUID] or guidToOwner[t.dstGUID] then
			tick_stats.pet_friendly = tick_stats.pet_friendly + 1 -- diagnostics only
		end

		check_cached_names(t)

		if self.debuglog_on then
			Private.LogDebugActors(t)
			self:LogDebugTrace("cleu", "%s src=%s dst=%s spell=%s amount=%s",
				tostring(t.event), tostring(t.srcName), tostring(t.dstName),
				tostring(t.spellname or t.spellid), tostring(t.amount))
		end

		for func, flags in next, combatlog_events[t.event] do
			local fail = false

			if flags.src_is_interesting_nopets then
				if t:SourceInGroup(true) then
					src_is_interesting = true
				else
					fail = true
				end
			end

			if not fail and flags.dst_is_interesting_nopets then
				if t:DestInGroup(true) then
					dst_is_interesting = true
				else
					fail = true
				end
			end

			if not fail and (flags.src_is_interesting or flags.src_is_not_interesting) then
				src_is_interesting = t:SourceInGroup() or t:SourceIsPet(true) or GetTempUnit(t.srcGUID)
				if (flags.src_is_interesting and not src_is_interesting) or (flags.src_is_not_interesting and src_is_interesting) then
					fail = true
				end
			end

			if not fail and (flags.dst_is_interesting or flags.dst_is_not_interesting) then
				dst_is_interesting = t:DestInGroup() or t:DestIsPet(true)
				if (flags.dst_is_interesting and not dst_is_interesting) or (flags.dst_is_not_interesting and dst_is_interesting) then
					fail = true
				end
			end

			if not fail then
				if tentative ~= nil then
					-- a group pet landing a hit is deliberate, not the stray
					-- tick this window guards against. guardians swing about
					-- once every 2s and never reach 5 events within it.
					if t:SourceIsPet(true) then
						tentative = 5
					else
						tentative = tentative + 1
					end
					if P.debug then self:Debug(format("\124cffffbb00Tentative\124r: %s (%d)", t.event, tentative)) end
					if tentative >= 5 then
						self:CancelTimer(tentative_timer, true)
						tentative_timer = nil
						tentative = nil
						self:Debug("\124cffffbb00StartCombat\124r: tentative combat")
						combat_start()
					end
				end

				-- avoid the rest of the code out of combat
				if not self.inCombat then return end
				func(t)
			end
		end

		check_boss_fight(self.current, t, src_is_interesting, dst_is_interesting)
	end
end
