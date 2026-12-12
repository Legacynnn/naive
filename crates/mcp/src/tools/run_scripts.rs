use naive_rpc::{RpcError, methods};
use serde_json::{Value, json};

use super::{ToolDef, Tools};

pub(super) const LIST: &str = "list_run_scripts";
pub(super) const SAVE: &str = "save_run_script";
pub(super) const DELETE: &str = "delete_run_script";

pub(super) const NAMES: [&str; 3] = [LIST, SAVE, DELETE];

const ICONS: [&str; 6] = ["play", "test", "lint", "configure", "build", "debug"];

fn project() -> Value {
    json!({ "type": "string", "description": "The project: its id, folder path or name (list_projects). Defaults to your chat's project." })
}

pub(super) fn catalog() -> Vec<ToolDef> {
    vec![
        ToolDef {
            name: LIST,
            description: "The project's run scripts: the commands Naive's ▶ button in the title bar runs in a terminal in the chat's folder (dev servers, builds, tests), each with its id, name, command and whether it's a setup script (run once as a new worktree is made). Also `importable`: scripts found in the repo's naive.json the person hasn't added yet.",
            input_schema: json!({ "type": "object", "properties": { "project": project() } }),
        },
        ToolDef {
            name: SAVE,
            description: "Add a run script to the project, or change one (give its `id` from list_run_scripts). The person runs it from the ▶ button in Naive's title bar, which also shows the localhost ports it opens. Use it when the person asks you to set up how their project runs: find the right command first (package.json scripts, Makefile, Procfile, README), e.g. `npm run dev`. The command runs in a login shell in the chat's checkout, with NAIVE_PROJECT_ROOT and NAIVE_WORKTREE_PATH set; chain steps with &&. `setup: true` makes it a setup script instead (installs dependencies as each new worktree is made), not offered on ▶.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "project": project(),
                    "id": { "type": "string", "description": "The script to change. Omit to add one." },
                    "name": { "type": "string", "description": "Its name on the menu, at most 80 characters, e.g. \"Dev server\"." },
                    "command": { "type": "string", "description": "What to run, as typed in a terminal." },
                    "icon": { "type": "string", "enum": ICONS, "default": "play" },
                    "setup": { "type": "boolean", "default": false }
                },
                "required": ["name", "command"]
            }),
        },
        ToolDef {
            name: DELETE,
            description: "Remove a run script from the project, by its id from list_run_scripts.",
            input_schema: json!({
                "type": "object",
                "properties": { "project": project(), "id": { "type": "string" } },
                "required": ["id"]
            }),
        },
    ]
}

fn plain(error: RpcError) -> String {
    match error {
        RpcError::Failed(message) => message,
        RpcError::UnknownMethod(_) => "This Naive has no run scripts yet; update Naive.".into(),
        other => other.to_string(),
    }
}

fn reply(snapshot: Value) -> Value {
    let scripts = snapshot["actions"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|a| {
            json!({
                "id": a["id"],
                "name": a["name"],
                "command": a["command"],
                "icon": a["icon"],
                "setup": a["runOnWorktreeCreate"].as_bool().unwrap_or(false),
            })
        })
        .collect::<Vec<_>>();
    let mut out = json!({ "scripts": scripts, "importable": snapshot["importableActions"] });
    if let Some(issue) = snapshot["projectFileIssue"].as_str() {
        out["naiveJsonIssue"] = json!(issue);
    }
    out
}

impl Tools {
    async fn run_script_space(&self, args: &Value) -> Result<String, String> {
        if let Some(project) = args
            .get("project")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|p| !p.is_empty())
        {
            let (space, _) = self
                .naive
                .resolve_target(Some(project), None)
                .await
                .map_err(|e| format!("{e:#}"))?;
            return space
                .map(|s| s.id)
                .ok_or_else(|| format!("No project {project}"));
        }
        let Some(chat) = self.naive.origin().chat_id.clone() else {
            return Err("Say which `project` (list_projects).".into());
        };
        let chat = self
            .naive
            .resolve_chat(&chat)
            .await
            .map_err(|e| format!("{e:#}"))?;
        chat.space_id
            .ok_or_else(|| "Your chat has no project: say which `project` (list_projects).".into())
    }

    pub(super) async fn run_scripts(&self, name: &str, args: Value) -> Result<Value, String> {
        let space = self.run_script_space(&args).await?;
        let snapshot = match name {
            LIST => {
                self.naive
                    .call_rpc(methods::LIST_PROJECT_ACTIONS, json!({ "spaceId": space }))
                    .await
            }
            SAVE => {
                let text = |key: &str| {
                    args.get(key)
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or_default()
                        .to_owned()
                };
                let (name, command) = (text("name"), text("command"));
                if name.is_empty() || command.is_empty() {
                    return Err("A run script needs a `name` and a `command`.".into());
                }
                let icon = text("icon");
                let icon = if ICONS.contains(&icon.as_str()) { icon } else { "play".into() };
                let id = args
                    .get("id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|id| !id.is_empty());
                self.naive
                    .call_rpc(
                        methods::UPSERT_PROJECT_ACTION,
                        json!({
                            "spaceId": space,
                            "actionId": id,
                            "action": {
                                "name": name,
                                "command": command,
                                "icon": icon,
                                "runOnWorktreeCreate": args.get("setup").and_then(Value::as_bool).unwrap_or(false),
                            }
                        }),
                    )
                    .await
            }
            _ => {
                let id = args.get("id").and_then(Value::as_str).unwrap_or_default();
                if id.trim().is_empty() {
                    return Err("Which script: its `id` (list_run_scripts).".into());
                }
                self.naive
                    .call_rpc(
                        methods::DELETE_PROJECT_ACTION,
                        json!({ "spaceId": space, "actionId": id.trim() }),
                    )
                    .await
            }
        }
        .map_err(plain)?;
        Ok(reply(snapshot))
    }
}
