local _, Skada = ...
local Private = Skada.Private
Skada:RegisterModule("Backlash", "mod_backlash_desc", function(L, P, _, _, M, O)
	local mode = Skada:NewModule("Backlash")
	local mode_target = mode:NewModule("Target List")

	local pairs, format, uformat, huge = pairs, string.format, Private.uformat, math.huge
	local classfmt = Skada.classcolors.format
	local mode_cols = nil

	local SPELL_INSTABILITY = 69766
	local BACKLASH = {[69770] = true, [71044] = true, [71045] = true, [71046] = true}
	local WINDOW = 0.0501
	local KEEP = 1
	local RED = {r = 1, g = 0.2, b = 0.2, colorStr = "ffff3333"}

	local stacks = {}
	local removals, nremovals = {}, 0
	local held, nheld = {}, 0
	local sum_damage, sum_explosions, sum_ambiguous, sum_unmatched = 0, 0, 0, 0

	local function log_explosion(set, name, guid, flags, count)
		local actor = Skada:GetActor(set, name, guid, flags)
		if not actor then return end

		actor.backlashn = (actor.backlashn or 0) + 1
		if not actor.backlashmax or count > actor.backlashmax then
			actor.backlashmax = count
		end
	end

	local function log_hit(set, name, guid, flags, dstName, amount, killed)
		local actor = Skada:GetActor(set, name, guid, flags)
		if not actor then return end

		set.backlash = (set.backlash or 0) + amount
		actor.backlash = (actor.backlash or 0) + amount
		if killed then
			actor.backlashkills = (actor.backlashkills or 0) + 1
		end

		if (set == Skada.total and not P.totalidc) or not dstName then return end

		actor.backlashtargets = actor.backlashtargets or {}
		local target = actor.backlashtargets[dstName]
		if not target then
			target = {amount = 0, killed = 0}
			actor.backlashtargets[dstName] = target
		end
		target.amount = target.amount + amount
		if killed then
			target.killed = target.killed + 1
		end
	end

	local function report(removal)
		if removal.hit then
			Skada:LogDebug("backlash", "%s exploded at %d stacks: %d hits, %d damage, %d killed",
				removal.name, removal.stacks, removal.nhits, removal.damage, removal.kills)
		else
			Skada:LogDebug("backlash", "Instability faded from %s at %d stacks with no Backlash hit",
				removal.name, removal.stacks)
		end
	end

	local function prune_removals(now)
		local kept = 0
		for i = 1, nremovals do
			local removal = removals[i]
			if now - removal.ts <= KEEP then
				kept = kept + 1
				removals[i], removals[kept] = removals[kept], removal
			else
				report(removal)
				removal.guid, removal.name, removal.flags = nil, nil, nil
			end
		end
		nremovals = kept
	end

	local function find_removal(ts)
		local found, count = nil, 0
		for i = 1, nremovals do
			local removal = removals[i]
			local dt = removal.ts - ts
			if dt <= WINDOW and dt >= -WINDOW then
				count = count + 1
				found = removal
			end
		end
		return found, count
	end

	local function settle(now)
		local kept = 0
		for i = 1, nheld do
			local entry = held[i]
			if now - entry.ts > WINDOW then
				local removal, count = find_removal(entry.ts)
				if count == 1 then
					if not removal.hit then
						removal.hit = true
						sum_explosions = sum_explosions + 1
						Skada:DispatchSets(log_explosion, removal.name, removal.guid, removal.flags, removal.stacks)
					end
					Skada:DispatchSets(log_hit, removal.name, removal.guid, removal.flags, entry.dstName, entry.amount, entry.killed)
					removal.nhits = removal.nhits + 1
					removal.damage = removal.damage + entry.amount
					if entry.killed then
						removal.kills = removal.kills + 1
					end
					sum_damage = sum_damage + entry.amount
				elseif count == 0 then
					sum_unmatched = sum_unmatched + 1
					Skada:LogDebug("backlash", "hit on %s for %d has no Instability fade within 50 ms, not credited",
						entry.dstName, entry.amount)
				else
					sum_ambiguous = sum_ambiguous + 1
					Skada:LogDebug("backlash", "hit on %s for %d matches %d fades within 50 ms, not credited",
						entry.dstName, entry.amount, count)
				end
				entry.dstName = nil
			else
				kept = kept + 1
				held[i], held[kept] = held[kept], entry
			end
		end
		nheld = kept
	end

	local function instability_aura(t)
		if nheld > 0 then settle(t.timestamp) end
		if t.spellid ~= SPELL_INSTABILITY then return end

		local guid, event = t.dstGUID, t.event
		if not guid then return end

		if event == "SPELL_AURA_APPLIED" then
			stacks[guid] = 1
		elseif event == "SPELL_AURA_APPLIED_DOSE" then
			stacks[guid] = t.amount or stacks[guid] or 1
		elseif event == "SPELL_AURA_REMOVED" then
			local now = t.timestamp
			prune_removals(now)

			nremovals = nremovals + 1
			local removal = removals[nremovals]
			if not removal then
				removal = {}
				removals[nremovals] = removal
			end
			removal.guid, removal.name, removal.flags = guid, t.dstName, t.dstFlags
			removal.stacks, removal.ts, removal.hit = stacks[guid] or 1, now, false
			removal.nhits, removal.damage, removal.kills = 0, 0, 0
			stacks[guid] = nil
		end
	end

	local function backlash_hit(t)
		if nheld > 0 then settle(t.timestamp) end
		if not BACKLASH[t.spellid] then return end
		if t.event == "SPELL_MISSED" and t.misstype ~= "ABSORB" then return end

		nheld = nheld + 1
		local entry = held[nheld]
		if not entry then
			entry = {}
			held[nheld] = entry
		end
		entry.ts, entry.dstName = t.timestamp, t.dstName
		entry.amount = (t.amount or 0) + (t.absorbed or 0)
		entry.killed = (t.overkill or 0) > 0
	end

	local function clear_state()
		for guid in pairs(stacks) do
			stacks[guid] = nil
		end
		prune_removals(huge)
		for i = 1, nheld do
			held[i].dstName = nil
		end
		nheld = 0
	end

	function mode:CombatLeave()
		settle(huge)
		clear_state()
		if sum_explosions > 0 or sum_ambiguous > 0 or sum_unmatched > 0 then
			Skada:LogDebug("backlash", "combat ended: %d explosions, %d damage credited, %d hits ambiguous, %d hits unmatched",
				sum_explosions, sum_damage, sum_ambiguous, sum_unmatched)
		end
		sum_damage, sum_explosions, sum_ambiguous, sum_unmatched = 0, 0, 0, 0
	end

	local function format_valuetext(d, actor, metadata)
		local kills = actor.backlashkills
		d.valuetext = Skada:FormatValueCols(
			mode_cols.Damage and Skada:FormatNumber(d.value),
			mode_cols.Explosions and uformat(L["explosions: %d, max stacks: %d"], actor.backlashn or 0, actor.backlashmax or 0),
			mode_cols.Kills and kills and kills > 0 and uformat(L["killed: %d"], kills)
		)

		if metadata and d.value > metadata.maxvalue then
			metadata.maxvalue = d.value
		end
	end

	function mode_target:Enter(win, id, label, class)
		win.actorid, win.actorname, win.actorclass = id, label, class
		win.title = format(L["%s's targets"], classfmt(class, label))
	end

	function mode_target:Update(win, set)
		win.title = uformat(L["%s's targets"], classfmt(win.actorclass, win.actorname))
		if not set or not win.actorname then return end

		local actor = set:GetActor(win.actorname, win.actorid)
		if not actor or not actor.backlash or not actor.backlashtargets then
			return
		elseif win.metadata then
			win.metadata.maxvalue = 0
		end

		local nr = 0
		for targetname, target in pairs(actor.backlashtargets) do
			nr = nr + 1

			local who = set:GetActor(targetname, nil, true)
			local d = win:actor(nr, who or target, who and who.enemy, targetname)
			d.value = target.amount
			d.color = nil
			d.valuetext = Skada:FormatValueCols(
				Skada:FormatNumber(target.amount),
				target.killed > 0 and uformat(L["killed: %d"], target.killed)
			)

			if win.metadata and d.value > win.metadata.maxvalue then
				win.metadata.maxvalue = d.value
			end
		end
	end

	function mode:Update(win, set)
		win.title = L["Backlash"]
		if not set then return end

		if win.metadata then
			win.metadata.maxvalue = 0
		end

		local threshold = M.backlashstacks or 4
		local nr = 0
		for actorname, actor in pairs(set.actors) do
			if actor and not actor.enemy and actor.backlash then
				nr = nr + 1

				local d = win:actor(nr, actor, actor.enemy, actorname)
				d.value = actor.backlash
				if (actor.backlashmax or 0) > threshold then
					d.color = RED
				else
					d.color = nil
				end
				format_valuetext(d, actor, win.metadata)
			end
		end
	end

	function mode_target:GetSetSummary(set, win)
		local actor = set and win and set:GetActor(win.actorname, win.actorid)
		return actor and actor.backlash
	end

	function mode:GetSetSummary(set)
		return set and set.backlash
	end

	function mode:AddToTooltip(set, tooltip)
		if set.backlash and set.backlash > 0 then
			tooltip:AddDoubleLine(L["Backlash"], Skada:FormatNumber(set.backlash), 1, 1, 1)
		end
	end

	function mode:OnEnable()
		mode_target.metadata = {showspots = true}
		self.metadata = {
			showspots = true,
			click1 = mode_target,
			columns = {Damage = true, Explosions = true, Kills = true},
			icon = [[Interface\ICONS\spell_arcane_arcane04]]
		}

		mode_cols = self.metadata.columns

		mode_target.nototal = true

		local flags_dst = {dst_is_interesting_nopets = true}
		Skada:RegisterForCL(instability_aura, flags_dst, "SPELL_AURA_APPLIED", "SPELL_AURA_APPLIED_DOSE", "SPELL_AURA_REMOVED")
		Skada:RegisterForCL(backlash_hit, flags_dst, "SPELL_DAMAGE", "SPELL_MISSED")
		Skada.RegisterMessage(self, "COMBAT_PLAYER_LEAVE", "CombatLeave")

		Skada:AddMode(self, "Other")
	end

	function mode:OnDisable()
		Skada.UnregisterAllMessages(self)
		clear_state()
		Skada:RemoveMode(self)
	end

	function mode:OnInitialize()
		M.backlashstacks = M.backlashstacks or 4

		O.modules.args.backlash = {
			type = "group",
			name = self.localeName,
			desc = format(L["Options for %s."], self.localeName),
			args = {
				header = {
					type = "description",
					name = self.localeName,
					fontSize = "large",
					image = [[Interface\ICONS\spell_arcane_arcane04]],
					imageWidth = 18,
					imageHeight = 18,
					imageCoords = Skada.cropTable,
					width = "full",
					order = 0
				},
				desc = {
					type = "description",
					name = L["opt_backlash_desc"],
					fontSize = "medium",
					width = "full",
					order = 1
				},
				backlashstacks = {
					type = "range",
					name = L["Stack threshold"],
					desc = L["opt_backlashstacks_desc"],
					min = 1,
					max = 20,
					step = 1,
					order = 10,
					width = "double"
				}
			}
		}
	end
end)
