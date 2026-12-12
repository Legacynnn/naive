local ds = require("@ds")
local locale = require("@ds/locale")
local MenuAt = require("@ds/menu_at")
local route = require("@app/screens/shell/route")
local sessions = require("@app/account/sessions")
local api = require("@app/screens/panel/home_api")
local state = require("@app/screens/panel/state")
local terminal_api = require("@app/screens/panel/terminal_api")
local Previews = require("@app/screens/panel/previews")

local M = {}

local actions_by = api.cache
local exited = ui.state("shell_run_exited", {} :: { [string]: boolean })

local function trim(s: string?): string
	return string.match(s or "", "^%s*(.-)%s*$") or ""
end

local function message(err: any): string
	return if type(err) == "table" and err.message then tostring(err.message) else tostring(err)
end

type Context = { sid: string, space: string, device: string, slot: string, key: string }

function M.context(): Context?
	local s = route.session:get()
	local sid = if type(s) == "table" then s.id elseif type(s) == "string" then s else nil
	if type(sid) ~= "string" then
		return nil
	end
	local chat: sessions.Chat? = nil
	for _, c in sessions.now:get().chats do
		if c.id == sid then
			chat = c
			break
		end
	end
	if not chat or not chat.project then
		return nil
	end
	for _, p in sessions.projects:get() do
		if p.id == chat.project then
			if p.device ~= chat.device then
				return nil
			end
			local key = state.key(sid, nil)
			if not key then
				return nil
			end
			return { sid = sid, space = p.id, device = chat.device, slot = `{chat.device}|{p.id}`, key = key }
		end
	end
	return nil
end

local function load(c: Context)
	local was = actions_by:peek()[c.slot]
	actions_by:set_key(c.slot, { state = "loading", snapshot = if was then was.snapshot else nil })
	api.actions(c.space, c.device):after(function(snapshot: any)
		actions_by:set_key(c.slot, { state = "ready", snapshot = snapshot })
	end, function(err: any)
		local m = message(err)
		local before = actions_by:peek()[c.slot]
		if before and before.snapshot then
			actions_by:set_key(c.slot, { state = "ready", snapshot = before.snapshot })
			return
		end
		actions_by:set_key(c.slot, {
			state = if m == "unsupported" then "unsupported" else "failed",
			message = m,
			snapshot = if before then before.snapshot else nil,
		})
	end)
end

local function entry(c: Context?): any?
	return if c then actions_by:get()[c.slot] else nil
end

local function scripts(c: Context?): { any }
	local e = entry(c)
	local snap = if e then e.snapshot else nil
	local out = {}
	for _, a in (if snap then snap.actions or {} else {}) :: { any } do
		if not a.setup then
			table.insert(out, a)
		end
	end
	return out
end

local function tab_of(c: Context, action: string?): state.Tab?
	for _, t in state.of(c.key).tabs do
		if t.kind == "terminal" and t.run and t.run.space == c.space and (action == nil or t.run.action == action) then
			return t
		end
	end
	return nil
end

local function run_tabs(c: Context): { state.Tab }
	local out = {}
	for _, t in state.of(c.key).tabs do
		if t.kind == "terminal" and t.run and t.run.space == c.space then
			table.insert(out, t)
		end
	end
	return out
end

local function live(c: Context?, action: string?): state.Tab?
	if not c then
		return nil
	end
	for _, t in run_tabs(c) do
		if (action == nil or t.run.action == action) and not exited:get()[`{c.key}\0{t.id}`] then
			return t
		end
	end
	return nil
end

local function open_panel()
	local ok, view = pcall(function(): any
		return (require :: any)("@app/screens/shell/view")
	end)
	if ok and view and view.set_files then
		view.set_files(true)
	end
end

local function stop_tab(c: Context, t: state.Tab)
	local ok, Terminal = pcall(function(): any
		return (require :: any)("@app/screens/panel/terminal")
	end)
	if ok and Terminal then
		Terminal.close(t)
	elseif t.terminal then
		terminal_api.close(t.terminal, t.device):after(function() end, function() end)
	end
	state.close(c.key, t.id)
	exited:set_key(`{c.key}\0{t.id}`, nil :: any)
end

function M.run(c: Context, a: any)
	local e = entry(c)
	if not e or e.state ~= "ready" then
		return
	end
	local old = tab_of(c, a.id)
	if old then
		stop_tab(c, old)
	end
	state.open(c.key, "terminal", { title = a.name, run = { space = c.space, device = c.device, chat = c.sid, action = a.id } })
	open_panel()
end

function M.stop(c: Context, action: string?)
	local t = tab_of(c, action)
	while t do
		stop_tab(c, t)
		t = tab_of(c, action)
	end
end

local function show(c: Context, action: string?)
	local t = tab_of(c, action)
	if t then
		state.activate(c.key, t.id)
		open_panel()
	end
end

local function open_url(c: Context, url: string)
	local ok, Panel = pcall(function(): any
		return (require :: any)("@app/screens/panel")
	end)
	if ok and Panel and Panel.open_url then
		Panel.open_url(c.sid, url)
	else
		require("@app/screens/panel/browser_api").open_externally(url)
	end
end

local function short(sv: any): string
	return `localhost:{sv.port}`
end

local function port_entries(c: Context, list: { any }): { any }
	local out: { any } = {}
	for _, sv in list do
		local url = sv.url
		table.insert(out, {
			label = if sv.name and sv.name ~= "" then `{short(sv)}  ·  {sv.name}` else short(sv),
			icon = "global",
			submenu = {
				{ label = locale.s("common.open"), icon = "global", on_select = function()
					open_url(c, url)
				end },
				{ label = locale.s("panel.home.port_open_external"), icon = "arrow-up-right", on_select = function()
					require("@app/screens/panel/browser_api").open_externally(url)
				end },
				{ label = locale.s("panel.home.port_copy"), icon = "copy", on_select = function()
					ui.clipboard.write(url)
					ds.toast.show { title = locale.s("panel.home.port_copied"), tone = "success" }
				end },
			},
		})
	end
	return out
end

M.Button = ui.component(function(props: { size: number }): Node
	local size = props.size
	local ctx = ui.computed(function(): Context?
		return M.context()
	end)
	local slot = ui.computed(function(): string?
		local c = ctx:get()
		return if c then c.slot else nil
	end)
	ui.effect(function()
		local s = slot:get()
		if not s or actions_by:peek()[s] then
			return
		end
		local c = ctx:peek()
		if c then
			load(c)
		end
	end)
	local sid = ui.computed(function(): string?
		local c = ctx:get()
		return if c then c.sid else nil
	end)
	ui.effect(function()
		local s = sid:get()
		if s then
			ui.on_cleanup(Previews.use(s))
		end
	end)
	-- An agent may have saved a script (save_run_script) during its turn.
	local turn = ui.computed(function(): string
		local s = sid:get()
		if not s then
			return ""
		end
		for _, c in sessions.now:get().chats do
			if c.id == s then
				return `{s}\0{if c.status == "working" then "working" else "idle"}`
			end
		end
		return s
	end)
	local last_turn = ""
	ui.effect(function()
		local t = turn:get()
		local was = last_turn
		last_turn = t
		if string.find(was, "\0working", 1, true) and not string.find(t, "\0working", 1, true) then
			local c = ctx:peek()
			if c then
				load(c)
			end
		end
	end)
	local ports = Previews.hold(function(): string?
		return sid:get()
	end)
	local function live_ports(): { any }
		local out = {}
		for _, sv in ports() do
			if not sv.closed then
				table.insert(out, sv)
			end
		end
		return out
	end

	local watched = ui.computed(function(): string
		local c = ctx:get()
		if not c then
			return ""
		end
		local parts = {}
		for _, t in run_tabs(c) do
			if t.terminal then
				table.insert(parts, `{c.key}\0{t.id}\0{t.terminal}\0{t.device or ""}`)
			end
		end
		return table.concat(parts, "\n")
	end)
	ui.effect(function()
		local w = watched:get()
		if w == "" then
			return
		end
		local list = string.split(w, "\n")
		local function poll()
			for _, line in list do
				local parts = string.split(line, "\0")
				local k, terminal, device = `{parts[1]}\0{parts[2]}`, parts[3], parts[4]
				terminal_api.status(terminal, if device ~= "" then device else nil):after(function(s: any)
					local gone = s ~= nil and s.exited == true
					if (exited:peek()[k] == true) ~= gone then
						exited:set_key(k, if gone then true else nil :: any)
					end
				end, function() end)
			end
		end
		poll()
		ui.every(2000, poll)
	end)

	local function running(): boolean
		return live(ctx:get(), nil) ~= nil
	end

	local editing = ui.use_state(false)
	local deleting = ui.use_state(false)
	local edit_id = ui.use_state(nil :: string?)
	local edit_icon = ui.use_state("play")
	local name = ui.use_state("")
	local command = ui.use_state("")
	local problem = ui.use_state(nil :: string?)
	local saving = ui.use_state(false)
	local function edit(a: any?)
		edit_id:set(if a then a.id else nil)
		edit_icon:set(if a and a.icon then a.icon else "play")
		name:set(if a then a.name or "" else locale.s("shell.title_bar.run_default_name"))
		command:set(if a then a.command or "" else "")
		problem:set(nil)
		saving:set(false)
		editing:set(true)
	end
	local function save()
		local c = ctx:peek()
		if not c or saving:peek() then
			return
		end
		local n, cmd = trim(name:peek()), trim(command:peek())
		local why: string? = nil
		if n == "" then
			why = "name"
		elseif utf8.len(n) and (utf8.len(n) :: number) > 80 then
			why = "name_long"
		elseif cmd == "" then
			why = "command"
		elseif #cmd > 16 * 1024 then
			why = "command_long"
		end
		if why then
			problem:set(locale.s(`panel.home.editor.err_{why}`))
			return
		end
		saving:set(true)
		problem:set(nil)
		local was = edit_id:peek()
		api.save_action(c.space, c.device, { id = was, name = n, command = cmd, icon = edit_icon:peek(), setup = false }):after(function(snapshot: any)
			actions_by:set_key(c.slot, { state = "ready", snapshot = snapshot })
			saving:set(false)
			editing:set(false)
		end, function(err: any)
			saving:set(false)
			problem:set(message(err))
		end)
	end
	local function delete()
		local c = ctx:peek()
		local id = edit_id:peek()
		if not c or not id then
			return
		end
		saving:set(true)
		api.delete_action(c.space, c.device, id):after(function(snapshot: any)
			actions_by:set_key(c.slot, { state = "ready", snapshot = snapshot })
			saving:set(false)
			editing:set(false)
		end, function(err: any)
			saving:set(false)
			problem:set(message(err))
		end)
	end

	local function menu_entries(): { any }
		local c = ctx:peek()
		if not c then
			return {}
		end
		local out: { any } = {}
		local list = scripts(c)
		local busy = 0
		table.insert(out, { heading = locale.s("shell.title_bar.run_scripts") })
		for _, a in list do
			if live(c, a.id) then
				busy += 1
				table.insert(out, {
					label = a.name,
					mark = function(): Node
						return ui.div { w = 16, h = 16, items = "center", justify = "center", ui.div { w = 7, h = 7, rounded = "$radius.full", bg = "$naive.status.working" } }
					end,
					submenu = {
						{ label = locale.s("shell.title_bar.run_show"), icon = "terminal", on_select = function()
							show(c, a.id)
						end },
						{ label = locale.s("shell.title_bar.run_restart"), icon = "refresh", on_select = function()
							M.run(c, a)
						end },
						{ label = locale.s("shell.title_bar.run_stop_plain"), icon = "stop", on_select = function()
							M.stop(c, a.id)
						end },
						{ separator = true },
						{ label = locale.s("shell.title_bar.run_edit_plain"), icon = "settings-minimalistic", on_select = function()
							edit(a)
						end },
					},
				})
			else
				table.insert(out, {
					label = a.name,
					icon = "action-play",
					on_select = function()
						M.run(c, a)
					end,
				})
			end
		end
		if busy > 0 then
			local open = live_ports()
			table.insert(out, { separator = true })
			table.insert(out, { heading = locale.s("shell.title_bar.run_ports") })
			if #open == 0 then
				table.insert(out, { label = locale.s("shell.title_bar.run_no_ports"), disabled = true })
			end
			for _, p in port_entries(c, open) do
				table.insert(out, p)
			end
		end
		table.insert(out, { separator = true })
		if busy > 1 then
			table.insert(out, { label = locale.s("shell.title_bar.run_stop_all"), icon = "stop", on_select = function()
				M.stop(c)
			end })
		end
		if #list == 1 then
			table.insert(out, { label = locale.s("shell.title_bar.run_edit", { name = list[1].name }), icon = "settings-minimalistic", on_select = function()
				edit(list[1])
			end })
		elseif #list > 1 then
			local each: { any } = {}
			for _, a in list do
				table.insert(each, { label = a.name, on_select = function()
					edit(a)
				end })
			end
			table.insert(out, { label = locale.s("shell.title_bar.run_edit_plain"), icon = "settings-minimalistic", submenu = each })
		end
		table.insert(out, { label = locale.s("shell.title_bar.run_new"), icon = "plus", on_select = function()
			edit(nil)
		end })
		return out
	end

	local function pressed(e: any): any
		local c = ctx:peek()
		if not c then
			return nil
		end
		local en = actions_by:peek()[c.slot]
		if not en or en.state ~= "ready" then
			load(c)
			return nil
		end
		load(c)
		if #scripts(c) == 0 then
			edit(nil)
			return nil
		end
		return MenuAt.show(e, menu_entries())
	end

	local editor = ds.Dialog {
		open = editing,
		size = "md",
		title = function(): string
			return locale.s(if edit_id:get() then "shell.title_bar.run_editor_edit" else "shell.title_bar.run_editor_add")
		end,
		confirm = {
			label = function(): string
				return locale.s(if saving:get() then "panel.home.editor.saving" else "panel.home.editor.save")
			end,
			keep_open = true,
			on_click = save,
		},
		ds.TextField { value = name, label = locale.t("panel.home.editor.name"), w_full = true },
		ds.TextArea {
			value = command,
			label = locale.t("panel.home.editor.command"),
			placeholder = "npm run dev",
			rows = 2,
			max_rows = 8,
			w_full = true,
			font = "$font.mono",
			autofocus = true,
		},
		ui.text {
			locale.t("shell.title_bar.run_editor_hint"),
			w_full = true,
			wrap = true,
			text_size = "$font.size.sm",
			color = "$text.tertiary",
		},
		ui.show(function(): boolean
			return problem:get() ~= nil
		end, ui.text {
			function(): string
				return problem:get() or ""
			end,
			literal = true,
			wrap = true,
			text_size = "$font.size.sm",
			color = "$danger",
		}),
		ui.show(function(): boolean
			return edit_id:get() ~= nil
		end, ui.row {
			w_full = true,
			ds.Button {
				locale.t("panel.home.editor.delete"),
				tone = "ghost",
				size = "sm",
				color = "$danger",
				on_click = function()
					deleting:set(true)
				end,
			},
		}),
	}
	local confirm_delete = ds.Dialog {
		open = deleting,
		tone = "danger",
		title = locale.t("panel.home.editor.delete_title") :: any,
		body = function(): string
			return locale.s("panel.home.editor.delete_body", { name = trim(name:get()) })
		end,
		confirm = { label = locale.t("panel.home.editor.delete_confirm") :: any, on_click = delete },
	}

	local pill = ui.show(function(): boolean
		return running() and #live_ports() > 0
	end, ui.row {
		id = "titlebar-run-ports",
		role = "button",
		label = function(): string
			local l = live_ports()
			return if l[1] then short(l[1]) else ""
		end,
		tooltip = locale.s("shell.title_bar.run_ports"),
		tooltip_placement = { side = "bottom", align = "center", offset = 6 },
		h = size,
		px = "$space.2",
		gap = "$space.1",
		items = "center",
		rounded = "$radius.full",
		cursor = "pointer",
		color = "$naive.bar.ink",
		hover = { bg = "$naive.bar.hover" },
		active = { bg = "$naive.bar.pressed" },
		on_press = function(e: any)
			local c = ctx:peek()
			local l = live_ports()
			if not c or #l == 0 then
				return
			end
			if #l == 1 then
				open_url(c, l[1].url)
				return
			end
			return MenuAt.show(e, port_entries(c, l))
		end,
		ui.div { w = 6, h = 6, rounded = "$radius.full", bg = "$naive.status.working", shrink = 0 },
		ui.text {
			function(): string
				local l = live_ports()
				if #l == 0 then
					return ""
				end
				return if #l > 1 then `{short(l[1])} +{#l - 1}` else short(l[1])
			end,
			literal = true,
			tabular = true,
			text_size = "$font.size.sm",
			weight = "$font.weight.medium",
		},
	})

	return ui.show(function(): boolean
		local c = ctx:get()
		local e = entry(c)
		return c ~= nil and not (e and e.state == "unsupported")
	end, ui.row {
		id = "titlebar-run",
		items = "center",
		gap = "$naive.space.hair",
		pill,
		ds.IconButton {
			id = "titlebar-run-play",
			label = function(): string
				local c = ctx:get()
				local e = entry(c)
				if e and e.state == "ready" and #scripts(c) == 0 then
					return locale.s("shell.title_bar.run_add")
				end
				return locale.s("shell.title_bar.run_menu")
			end,
			tooltip_side = "bottom",
			w = size + 12,
			h = size,
			tone = "bar",
			lit = running,
			on_press = pressed,
			ui.row {
				items = "center",
				gap = "$naive.space.hair",
				ui.div {
					relative = true,
					ds.Icon { name = "action-play", size = 16 },
					ui.show(running, ui.div {
						absolute = true,
						right = -2,
						top = -2,
						w = 7,
						h = 7,
						rounded = "$radius.full",
						bg = "$naive.status.working",
						border = 1,
						border_color = "$naive.bar.bg",
					}),
				},
				ds.Icon { name = "alt-arrow-down", size = 10 },
			},
		},
		editor,
		confirm_delete,
	})
end)

return M
