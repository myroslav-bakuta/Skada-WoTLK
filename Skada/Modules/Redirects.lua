local _, Skada = ...
local Private = Skada.Private
Skada:RegisterModule("Redirects", "mod_redirects_desc", function(L, P)
	local mode = Skada:NewModule("Redirects")
	local mode_target = mode:NewModule("Target List")

	local pairs, format, uformat = pairs, string.format, Private.uformat
	local band, GetTime, CreateFrame = bit.band, GetTime, CreateFrame
	local GetPartyAssignment, UnitName = GetPartyAssignment, UnitName
	local classfmt = Skada.classcolors.format
	local mode_cols = nil

	local SPELL_MISDIRECTION = 34477
	local SPELL_TRICKS = 57934
	local BUFFER_WINDOW = 30
	local buffer, buffered, frame = {}, 0, nil
	local RED = {r = 1, g = 0.2, b = 0.2, colorStr = "ffff3333"}

	local function format_valuetext(d, total, metadata, subview)
		d.valuetext = Skada:FormatValueCols(
			mode_cols.Count and Skada:FormatNumber(d.value),
			mode_cols[subview and "sPercent" or "Percent"] and Skada:FormatPercent(d.value, total)
		)

		if metadata and d.value > metadata.maxvalue then
			metadata.maxvalue = d.value
		end
	end

	local function is_tank(set, dstGUID, dstName)
		if Skada.GetUnitRole(dstGUID) == "TANK" then return true end

		local actor = set and dstName and set:GetActor(dstName)
		if actor and actor.role == "TANK" then return true end

		if dstName then
			for unit in Skada.UnitIterator(true) do
				if UnitName(unit) == dstName and GetPartyAssignment("MAINTANK", unit) then
					return true
				end
			end
		end
		return false
	end

	local function log_redirect(set, srcName, srcGUID, srcFlags, dstName, nontank)
		local actor = Skada:GetActor(set, srcName, srcGUID, srcFlags)
		if not actor then return end

		set.redirect = (set.redirect or 0) + 1
		actor.redirect = (actor.redirect or 0) + 1
		if nontank then
			actor.redirectnt = (actor.redirectnt or 0) + 1
		end

		if (set == Skada.total and not P.totalidc) or not dstName then return end

		actor.redirecttargets = actor.redirecttargets or {}
		local target = actor.redirecttargets[dstName]
		if not target then
			target = {n = 0}
			actor.redirecttargets[dstName] = target
		end
		target.n = target.n + 1
		if nontank then
			target.nt = true
		end
	end

	local function redirect_cast(t)
		local spellid = t.spellid
		if spellid ~= SPELL_MISDIRECTION and spellid ~= SPELL_TRICKS then return end

		local nontank = not is_tank(Skada.current, t.dstGUID, t.dstName)
		Skada:LogDebug("redirect", "%s: %s > %s%s", t.spellname or spellid, t.srcName or "?", t.dstName or "?",
			nontank and " (not a tank)" or "")
		Skada:DispatchSets(log_redirect, t.srcName, t.srcGUID, t.srcFlags, t.dstName, nontank)
	end

	local function buffer_prune(now)
		local drop = 0
		while drop < buffered and now - buffer[drop + 1].time > BUFFER_WINDOW do
			drop = drop + 1
		end
		if drop == 0 then return end

		local kept = buffered - drop
		for i = 1, kept do
			buffer[i], buffer[drop + i] = buffer[drop + i], buffer[i]
		end
		buffered = kept
	end

	function mode:BufferCast(srcName, srcGUID, srcFlags, dstGUID, dstName, now)
		buffer_prune(now)
		buffered = buffered + 1

		local entry = buffer[buffered]
		if not entry then
			entry = {}
			buffer[buffered] = entry
		end
		entry.time, entry.srcName, entry.srcGUID = now, srcName, srcGUID
		entry.srcFlags, entry.dstGUID, entry.dstName = srcFlags, dstGUID, dstName
	end

	function mode:FlushBuffer(now)
		for i = 1, buffered do
			local entry = buffer[i]
			if now - entry.time <= BUFFER_WINDOW then
				local nontank = not is_tank(Skada.current, entry.dstGUID, entry.dstName)
				Skada:LogDebug("redirect", "pull: counting %s > %s cast %.1f s before it%s", entry.srcName or "?",
					entry.dstName or "?", now - entry.time, nontank and " (not a tank)" or "")
				Skada:DispatchSets(log_redirect, entry.srcName, entry.srcGUID, entry.srcFlags, entry.dstName, nontank)
			else
				Skada:LogDebug("redirect", "pull: dropping %s > %s cast %.1f s before it", entry.srcName or "?",
					entry.dstName or "?", now - entry.time)
			end
			entry.srcName, entry.srcGUID, entry.dstGUID, entry.dstName = nil, nil, nil, nil
		end
		buffered = 0
	end

	function mode:CombatEnter()
		self:FlushBuffer(GetTime())
	end

	local function out_of_combat_event(_, event, _, subevent, srcGUID, srcName, srcFlags, dstGUID, dstName, _, spellid)
		if Skada.current ~= nil or subevent ~= "SPELL_CAST_SUCCESS" then return end
		if spellid ~= SPELL_MISDIRECTION and spellid ~= SPELL_TRICKS then return end
		if not srcFlags or band(srcFlags, 0x400) == 0 or band(srcFlags, 0x7) == 0 then return end
		Skada:LogDebug("redirect", "out of combat: %s > %s, held for the next pull", srcName or "?", dstName or "?")
		mode:BufferCast(srcName, srcGUID, srcFlags, dstGUID, dstName, GetTime())
	end

	function mode_target:Enter(win, id, label, class)
		win.actorid, win.actorname, win.actorclass = id, label, class
		win.title = format(L["%s's targets"], classfmt(class, label))
	end

	function mode_target:Update(win, set)
		win.title = uformat(L["%s's targets"], classfmt(win.actorclass, win.actorname))
		if not set or not win.actorname then return end

		local actor = set:GetActor(win.actorname, win.actorid)
		local total = actor and actor.redirect
		if not total or total == 0 or not actor.redirecttargets then
			return
		elseif win.metadata then
			win.metadata.maxvalue = 0
		end

		local nr = 0
		for targetname, target in pairs(actor.redirecttargets) do
			nr = nr + 1

			local who = set:GetActor(targetname, nil, true)
			local d = win:actor(nr, who or target, who and who.enemy, targetname)
			d.value = target.n
			d.color = nil
			format_valuetext(d, total, win.metadata, true)
			if target.nt then
				d.valuetext = format("|c%s%s|r  %s", RED.colorStr, L["not a tank"], d.valuetext or "")
			end
		end
	end

	function mode:Update(win, set)
		win.title = L["Redirects"]
		if not set then return end

		local total = set.redirect or 0
		if win.metadata then
			win.metadata.maxvalue = 0
		end

		local nr = 0
		for actorname, actor in pairs(set.actors) do
			if actor and not actor.enemy then
				local count = actor.redirect
				if count or actor.class == "HUNTER" or actor.class == "ROGUE" then
					nr = nr + 1

					local d = win:actor(nr, actor, actor.enemy, actorname)
					d.value = count or 0
					if count then
						d.color = nil
					else
						d.color = RED
					end
					format_valuetext(d, total, win.metadata)
				end
			end
		end
	end

	function mode_target:GetSetSummary(set, win)
		local actor = set and win and set:GetActor(win.actorname, win.actorid)
		return actor and actor.redirect
	end

	function mode:GetSetSummary(set)
		return set and set.redirect
	end

	function mode:AddToTooltip(set, tooltip)
		if set.redirect and set.redirect > 0 then
			tooltip:AddDoubleLine(L["Redirects"], set.redirect, 1, 1, 1)
		end
	end

	function mode:OnEnable()
		mode_target.metadata = {showspots = true}
		self.metadata = {
			showspots = true,
			click1 = mode_target,
			columns = {Count = true, Percent = false, sPercent = false},
			icon = [[Interface\ICONS\ability_hunter_misdirection]]
		}

		mode_cols = self.metadata.columns

		mode_target.nototal = true

		Skada:RegisterForCL(redirect_cast, {src_is_interesting_nopets = true}, "SPELL_CAST_SUCCESS")

		frame = frame or CreateFrame("Frame")
		frame:SetScript("OnEvent", out_of_combat_event)
		frame:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
		Skada.RegisterMessage(self, "COMBAT_PLAYER_ENTER", "CombatEnter")

		Skada:AddMode(self, "Other")
	end

	function mode:OnDisable()
		if frame then
			frame:UnregisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
		end
		Skada.UnregisterAllMessages(self)
		buffered = 0
		Skada:RemoveMode(self)
	end
end)
