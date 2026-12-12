# Sidebar workspaces

A sidebar row in worktree mode is a workspace: a stored object with its own id,
title and place, that chats join. Today it is derived from its chats (the row's id
is its oldest chat, its title that chat's), and the links that exist
(`shell_workspace_of`, `shell_worktree_titles`) are per-Mac UI state.

## Goals

- A workspace's identity, title, pin and section survive its chats being archived,
  deleted or auto-archived.
- Archive, unarchive and delete act on a workspace as one thing.
- A workspace made with New workspace has its row at once, before its first message.
- Auto-archive works per workspace and never takes a chat open as a tab or pane.
- One place prunes what points at chats and workspaces that are gone.
- Signed-in profiles sync all of it across devices, as sections do.

## Storage (registry rows, as sections)

`workspace` already names the registry host in the engine (`WorkspaceHost`,
`proto/src/workspace.rs`), so the rows are named for the sidebar:

- `sidebarDesks/<id>` `{ title, project, device, cwd, branch, createdAt, archivedAt,
  deleted, orderKey }`, one row per workspace. Fields merge by clock, so a rename on
  one Mac and an archive on another both hold.
- `sidebarDeskOf/<chatId>` `{ desk }`, one row per chat: which workspace it is in.
  A field per chat, not a list on the workspace, so two devices adding chats to one
  workspace both survive.

Camel-case kinds and fields (the edge's `validateOp` refuses underscores). The edge
already accepts new user kinds; runners (Cloud machines) are refused, as for
sections.

Pins and sections place workspaces, not chats: `sidebarLocations/<deskId>` uses
the workspace's id where it used the lead chat's, and the import moves a lead
chat's pin or section onto its workspace. `reconcile_sidebar_pins_with` must count
workspace ids as live, or it unpins them.

Delete on a workspace deletes every chat in it (subagents and side chats with
them) and marks the workspace deleted, after one confirmation that counts them.

## Derived workspaces

A chat with no `sidebarDeskOf` row (made by an older app, a phone, the CLI, before
this change) still groups by checkout as today. The first time this device sees
such a group it materializes it: the id is derived from the group's key
(`d-<hash(device, cwd or project)>`), so two devices doing it at once write the same
row and converge. Its title is the lead chat's title at that moment, and stays.

## Host ↔ UI contract

`now.places` (host → UI) gains, beside `pinned` and `sections`:

- `desks`: a list, in placed order, of the live (not deleted) workspaces:
  `{ id, title, project?, device?, cwd?, branch?, created, archived }`. `created`
  is Unix seconds; `archived` a bool; `title` "" when none chosen.
- `desk_of`: `{ [chatId]: deskId }`, for chats with a row.
- Both are absent (nil) when the engine lacks `sidebar-desks-v1` or the profile is
  signed out: the UI then keeps its local `shell_workspace_of` / titles as today.

`sessions.desks` (UI → host), a separate action from `sessions.places` so pin
edits never carry desks, takes `{ desks, desk_of }`. The host diffs them against
what it expects and sends `SidebarPinChange::Desk` changes in the same ordered queue
as pins and sections: a desk new to the list is an upsert, one missing is a delete,
a changed title a rename, a changed `archived` an archive or unarchive, a changed
`desk_of` entry an assign (nil: unassign). Queued changes show in what it publishes
until the engine answers, as pins do. Without the capability it drops them.
`sessions.places` never touches desks.

`pinned` and `sections[].sessions` may name desk ids as well as chat ids.

## Layers

1. `crates/proto`: `SidebarDesk`, `desks` and `deskOf` on `SidebarPreferences`,
   a `SidebarDeskChange` enum (upsert, rename, archive, unarchive, delete, assign,
   move), capability `sidebar-desks-v1`.
2. `crates/doc` registry: read and write the two kinds; tests next to the section
   ones (concurrent assign, rename vs archive, delete, older clients).
3. `crates/engine`: `MutateParams::ChangeSidebarDesk`, published in
   `SidebarPreferencesState`; reconcile keeps workspace ids; advertise the capability.
4. `apps/zgx/src/sessions.rs`: `places_of_value` / `places_of_json` / `changes()`
   carry desks; the queue sends `changeSidebarDesk`; without the capability, refused
   as `outdated` and kept local.
5. Luau: `worktree.luau` reads `sessions.now.places.desks`. Its API (`key_of`, `all`,
   `assign`, `rename`, `title`) stays, so callers barely change. New workspace
   upserts a desk at once (its row shows, with its draft). Workspace-level archive,
   unarchive, delete. Archived shelf groups by workspace. Auto-archive sweeps
   workspaces, skipping open tabs. Tabs, `last` and `recent` pruned of gone ids.
6. Migration: after an authoritative snapshot, import `shell_workspace_of` and
   `shell_worktree_titles` (skipping ids that exist), then drop the local copies, as
   the section import does.

Signed-out profiles keep using local settings, through the same Luau shape.

## As built

- Every row's id is its workspace's (`ws:<id>` as a key). A chat with no link groups
  under `d-<hash of its checkout>`, written to the store only when something needs
  it (a pin, a section, a rename, an archive, or its title kept before its lead
  chat goes). `route.open_session` and `splits.dragged` turn a row id into the chat
  last open there.
- Deleting a `d-` workspace resets it (title cleared, archived, links dropped)
  instead of deleting it, since the engine never revives a deleted id and that
  checkout's next chat comes back to the same one.
- A link claimed before the engine has its chat waits on this Mac
  (`shell_desk_pending`) and goes once the chat appears: the engine refuses a link
  to a chat it doesn't know.
- Terminal agents' links stay on this Mac (`shell_agent_desks`); `term:` ids never
  reach the engine.
- Without the engine's support the same store lives in `shell_desks` on this Mac,
  and uploads once the engine has it.

## Not in this

Phone and web apps: they keep listing chats; they ignore the new kinds.
Splitting terminal agents, and confirming before an agent tab's × kills it (phase 3).
