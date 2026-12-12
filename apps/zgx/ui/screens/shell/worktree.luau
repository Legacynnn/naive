local sessions = require("@account/sessions")
local SessionRow = require("@ds/session_row")
local terminal_agents = require("@app/screens/shell/terminal_agents")

local M = {}

export type Worktree = {
	key: string,
	id: string,
	stored: boolean,
	own_title: string,
	archived: boolean,
	project: string?,
	device: string,
	cwd: string?,
	branch: string?,
	main: boolean,
	lead: string,
	chats: { sessions.Chat },
	updated: number,
	created: number,
}

export type Store = { desks: { sessions.Desk }, desk_of: { [string]: string } }

M.enabled = ui.persist("shell_sidebar_worktrees", true)
-- Only a layout with the header's tabs (Naive v3) can reach a worktree's other chats.
M.capable = ui.shared("shell.session_tabs", false)
M.off = ui.shared("shell.worktrees_off", false)
M.on = ui.computed(function(): boolean
	return M.enabled:get() and M.capable:get() and not M.off:get()
end)
M.sort = ui.persist("shell_tabs_sort", "manual")
M.last = ui.persist("shell_worktree_last", {} :: { [string]: string })
M.titles = ui.persist("shell_worktree_titles", {} :: { [string]: string })
M.assigned = ui.persist("shell_workspace_of", {} :: { [string]: string })

local kept = ui.persist("shell_desks", { desks = {}, desk_of = {} } :: Store)
-- Terminal agents live on this Mac alone, so their workspace does too.
local agent_desk = ui.persist("shell_agent_desks", {} :: { [string]: string })
-- A chat claimed before the engine has it: the engine refuses a link to a chat it doesn't know yet.
local pending = ui.persist("shell_desk_pending", {} :: { [string]: string })
local mine = ui.state("shell_desks_mine", nil :: Store?)
local mine_at = 0
local ANSWER_MS = 5000

local function same(a: any, b: any): boolean
	if type(a) ~= "table" or type(b) ~= "table" then
		return a == b
	end
	for k, v in a do
		if not same(v, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

M.synced = ui.computed(function(): boolean
	return sessions.places:get().desks ~= nil
end)

M.store = ui.computed(function(): Store
	local p = sessions.places:get()
	if p.desks ~= nil then
		return mine:get() or { desks = p.desks :: { sessions.Desk }, desk_of = p.desk_of or {} }
	end
	return kept:get()
end)

ui.effect(function()
	local p = sessions.places:get()
	local m = mine:peek()
	if not m or p.desks == nil then
		return
	end
	if same({ desks = p.desks, desk_of = p.desk_of or {} }, m) or ui.now() - mine_at > ANSWER_MS then
		mine:set(nil)
	end
end)

local function copy(s: Store): Store
	local desks = {}
	for _, d in s.desks do
		table.insert(desks, table.clone(d))
	end
	return { desks = desks, desk_of = table.clone(s.desk_of) }
end

local function write(edit: (Store) -> ())
	local next = copy(M.store:peek())
	edit(next)
	if same(next, M.store:peek()) then
		return
	end
	if M.synced:peek() then
		mine_at = ui.now()
		mine:set(next)
		sessions.set_desks(next)
	else
		kept:set(next)
	end
end

local function find(s: Store, id: string): sessions.Desk?
	for _, d in s.desks do
		if d.id == id then
			return d
		end
	end
	return nil
end

local function trimmed(path: string?): string?
	if not path or path == "" then
		return nil
	end
	return (string.gsub(path, "/+$", ""))
end

local function projects_by_id(): { [string]: sessions.Project }
	local out: { [string]: sessions.Project } = {}
	for _, p in sessions.projects:get() do
		out[p.id] = p
	end
	return out
end

local function is_linked(cwd: string?, project: sessions.Project?): boolean
	if not cwd then
		return false
	end
	if string.find(cwd, "/.naive/worktrees/", 1, true) then
		return true
	end
	local root = if project then trimmed(project.path) else nil
	if not root then
		return false
	end
	return cwd ~= root and string.sub(cwd, 1, #root + 1) ~= root .. "/"
end

local function fnv(s: string, h: number): string
	for i = 1, #s do
		h = bit32.bxor(h, string.byte(s, i))
		h = (bit32.lshift(h, 24) + h * 403) % 4294967296
	end
	return string.format("%08x", h)
end

-- Two devices grouping the same checkout name it alike, so their writes meet on one row.
function M.derived_id(key: string): string
	return `d-{fnv(key, 2166136261)}{fnv(key, 3735928559)}`
end

local function checkout_key(c: sessions.Chat, by: { [string]: sessions.Project }): string
	if not c.project then
		return `chat:{c.id}`
	end
	local cwd = trimmed(c.cwd)
	if is_linked(cwd, by[c.project]) then
		return `{c.device}:{cwd}`
	end
	return `{c.device}:project:{c.project}`
end

local function desk_id_of(c: sessions.Chat, by: { [string]: sessions.Project }, s: Store, live: { [string]: boolean }): string
	local own = if terminal_agents.is(c.id) then agent_desk:peek()[c.id] else (s.desk_of[c.id] or pending:peek()[c.id])
	if own and live[own] then
		return own
	end
	return M.derived_id(checkout_key(c, by))
end

local function live_ids(s: Store): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, d in s.desks do
		out[d.id] = true
	end
	return out
end

function M.key_of(c: sessions.Chat, by: { [string]: sessions.Project }?, store: Store?): string
	local s = store or M.store:peek()
	return `ws:{desk_id_of(c, by or projects_by_id(), s, live_ids(s))}`
end

local function group(chats: { sessions.Chat }, by: { [string]: sessions.Project }, s: Store): { [string]: Worktree }
	local live = live_ids(s)
	local out: { [string]: Worktree } = {}
	for _, c in chats do
		local id = desk_id_of(c, by, s, live)
		local key = `ws:{id}`
		local w = out[key]
		if not w then
			local d = find(s, id)
			local p = if c.project then by[c.project] else nil
			local cwd = trimmed(c.cwd)
			w = {
				key = key,
				id = id,
				stored = d ~= nil,
				own_title = if d then d.title else "",
				archived = if d then d.archived else false,
				project = c.project,
				device = c.device,
				cwd = if is_linked(cwd, p) then cwd else (if p then trimmed(p.path) else cwd),
				branch = c.branch,
				main = not is_linked(cwd, p),
				lead = c.id,
				chats = {},
				updated = 0,
				created = c.created,
			}
			out[key] = w
		end
		table.insert(w.chats, c)
		if c.created < w.created then
			w.created = c.created
			w.lead = c.id
		end
		if c.updated > w.updated then
			w.updated = c.updated
			if c.branch then
				w.branch = c.branch
			end
		end
	end
	for _, w in out do
		table.sort(w.chats, function(a, b)
			if a.created ~= b.created then
				return a.created < b.created
			end
			return a.id < b.id
		end)
	end
	return out
end

M.all = ui.computed(function(): { [string]: Worktree }
	local all = table.clone(sessions.chats:get())
	for _, c in terminal_agents.chats:get() do
		table.insert(all, c)
	end
	agent_desk:get()
	pending:get()
	return group(all, projects_by_id(), M.store:get())
end)

-- The workspaces whose chats are all archived, by key, for the Archived shelf.
M.archived = ui.computed(function(): { [string]: Worktree }
	local out = group(sessions.now:get().archived or {}, projects_by_id(), M.store:get())
	local live = M.all:get()
	for key in live do
		out[key] = nil
	end
	return out
end)

local archived_by_chat = ui.computed(function(): { [string]: string }
	local out: { [string]: string } = {}
	for key, w in M.archived:get() do
		out[w.id] = key
		for _, c in w.chats do
			out[c.id] = key
		end
	end
	return out
end)

function M.archived_of(id: string): string?
	return archived_by_chat:get()[id]
end

M.by_chat = ui.computed(function(): { [string]: string }
	local out: { [string]: string } = {}
	for key, w in M.all:get() do
		out[w.id] = key
		for _, c in w.chats do
			out[c.id] = key
		end
	end
	return out
end)

function M.of(id: string?, peek: boolean?): string?
	if not id then
		return nil
	end
	return (if peek then M.by_chat:peek() else M.by_chat:get())[id]
end

function M.id_of(key: string?): string?
	return if key then string.match(key, "^ws:(.+)$") else nil
end

function M.get(key: string?): Worktree?
	if not key then
		return nil
	end
	return M.all:get()[key]
end

-- A row's id (its workspace's) as the chat to open there; any other id as it is.
function M.chat_for(id: string): string
	local key = M.by_chat:peek()[id]
	local w = if key then M.all:peek()[key] else nil
	if w and w.id == id then
		return M.resume(key :: string) or w.lead
	end
	return id
end

local function desk_from(w: Worktree?, id: string, title: string?): sessions.Desk
	return {
		id = id,
		title = title or "",
		project = if w then w.project else nil,
		device = if w then w.device else nil,
		cwd = if w then w.cwd else nil,
		branch = if w then w.branch else nil,
		created = if w then w.created else os.time(),
		archived = false,
	}
end

-- Its row written down, so a pin, a section or a title can name it.
function M.ensure(w: Worktree)
	if w.stored then
		return
	end
	write(function(s)
		if not find(s, w.id) then
			table.insert(s.desks, desk_from(w, w.id))
		end
	end)
end

function M.assign(chat: string, workspace: string)
	local agent = terminal_agents.is(chat)
	if agent then
		agent_desk:set_key({ chat }, workspace)
	end
	local known = false
	for _, c in sessions.chats:peek() do
		if c.id == chat then
			known = true
			break
		end
	end
	if not agent and not known then
		pending:set_key({ chat }, workspace)
	end
	write(function(s)
		if not find(s, workspace) then
			table.insert(s.desks, desk_from(nil, workspace))
		end
		local d = find(s, workspace) :: sessions.Desk
		d.archived = false
		if not agent and known then
			s.desk_of[chat] = workspace
		end
	end)
end

function M.title(w: Worktree, project_name: string?): string
	if w.own_title ~= "" then
		return w.own_title
	end
	if w.main then
		return w.branch or project_name or ""
	end
	for _, c in w.chats do
		if c.id == w.lead then
			return if c.title ~= "" then c.title else (w.branch or "")
		end
	end
	return w.branch or ""
end

function M.rename(key: string, title: string?)
	local w = M.all:peek()[key] or M.archived:peek()[key]
	local id = M.id_of(key)
	if not id then
		return
	end
	write(function(s)
		local d = find(s, id)
		if not d then
			d = desk_from(w, id)
			table.insert(s.desks, d :: sessions.Desk)
		end
		;(d :: sessions.Desk).title = title or ""
	end)
end

-- Before the chat its title comes from goes, the title is kept as its own.
function M.freeze(w: Worktree, project_name: string?)
	if w.own_title ~= "" then
		return
	end
	local title = M.title(w, project_name)
	if title ~= "" then
		M.rename(w.key, title)
	else
		M.ensure(w)
	end
end

function M.set_archived(w: Worktree, archived: boolean)
	write(function(s)
		local d = find(s, w.id)
		if not d then
			d = desk_from(w, w.id)
			table.insert(s.desks, d :: sessions.Desk)
		end
		;(d :: sessions.Desk).archived = archived
	end)
end

-- A checkout's own id comes back with its next chat, and the engine never revives a deleted one: reset, not deleted.
function M.forget(w: Worktree)
	local derived = string.sub(w.id, 1, 2) == "d-"
	write(function(s)
		for i, d in s.desks do
			if d.id == w.id then
				if derived then
					d.title = ""
					d.archived = true
				else
					table.remove(s.desks, i)
				end
				break
			end
		end
		for chat, id in s.desk_of do
			if id == w.id then
				s.desk_of[chat] = nil
			end
		end
	end)
end

function M.pressing(w: Worktree, asked: { [string]: string }?): string?
	local list: { any } = {}
	for _, c in w.chats do
		local s = c.status
		local a = asked and asked[c.id]
		if a == "approval" then
			s = "approval"
		elseif a == "question" then
			s = "input"
		end
		table.insert(list, { status = s })
	end
	return SessionRow.pressing(list :: any)
end

function M.working(w: Worktree): number
	local n = 0
	for _, c in w.chats do
		if c.status == "working" or c.status == "waiting" then
			n += 1
		end
		n += (c.running_subagents or 0) + (c.working_side_chats or 0)
	end
	return n
end

function M.remember(id: string)
	local key = M.by_chat:peek()[id]
	if not key then
		return
	end
	local last = M.last:peek()
	if last[key] ~= id then
		local next = table.clone(last)
		next[key] = id
		M.last:set(next)
	end
end

function M.resume(key: string): string?
	local w = M.all:peek()[key]
	if not w then
		return nil
	end
	local id = M.last:peek()[key]
	for _, c in w.chats do
		if c.id == id then
			return id
		end
	end
	local best: sessions.Chat? = nil
	for _, c in w.chats do
		if not best or c.updated > best.updated then
			best = c
		end
	end
	return if best then best.id else w.lead
end

-- Links and titles kept on this Mac before workspaces were stored move into the store, once.
ui.effect(function()
	local assigned = M.assigned:get()
	local titles = M.titles:get()
	local here = kept:get()
	local synced = M.synced:get()
	local upload = synced and (#here.desks > 0 or next(here.desk_of) ~= nil)
	if next(assigned) == nil and next(titles) == nil and not upload then
		return
	end
	local now = sessions.now:get()
	if now.state ~= "ready" or (synced and not now.places_ready) then
		return
	end
	write(function(s)
		if upload then
			for _, d in here.desks do
				if not find(s, d.id) then
					table.insert(s.desks, table.clone(d))
				end
			end
			for chat, id in here.desk_of do
				if not s.desk_of[chat] then
					s.desk_of[chat] = id
				end
			end
		end
		for chat, id in assigned do
			if not find(s, id) then
				table.insert(s.desks, desk_from(nil, id))
			end
			if not s.desk_of[chat] then
				s.desk_of[chat] = id
			end
		end
		for key, title in titles do
			local id = M.id_of(key) or M.derived_id(key)
			local d = find(s, id)
			if not d then
				d = desk_from(nil, id)
				table.insert(s.desks, d :: sessions.Desk)
			end
			if (d :: sessions.Desk).title == "" then
				(d :: sessions.Desk).title = title
			end
		end
	end)
	M.assigned:set({})
	M.titles:set({})
	if upload then
		kept:set({ desks = {}, desk_of = {} })
	end
end)

ui.effect(function()
	local waiting = pending:get()
	if next(waiting) == nil then
		return
	end
	local here: { [string]: boolean } = {}
	for _, c in sessions.chats:get() do
		here[c.id] = true
	end
	local landed: { [string]: string } = {}
	local left = table.clone(waiting)
	local any = false
	for chat, id in waiting do
		if here[chat] then
			landed[chat] = id
			left[chat] = nil
			any = true
		end
	end
	if not any then
		return
	end
	pending:set(left)
	write(function(s)
		for chat, id in landed do
			if find(s, id) then
				s.desk_of[chat] = id
			end
		end
	end)
end)

-- What points at workspaces that are gone goes with them.
ui.effect(function()
	if sessions.now:get().state ~= "ready" then
		return
	end
	local all = M.all:get()
	local old = M.archived:get()
	local last = M.last:peek()
	local pruned: { [string]: string }? = nil
	for key in last do
		if not all[key] and not old[key] then
			pruned = pruned or table.clone(last)
			;(pruned :: any)[key] = nil
		end
	end
	if pruned then
		M.last:set(pruned)
	end
end)

return M
