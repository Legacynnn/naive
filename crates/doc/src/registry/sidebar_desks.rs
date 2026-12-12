use super::*;
use naive_proto::{SidebarDesk, SidebarDeskChange, valid_pin_order_key};

const DESKS: &str = "sidebarDesks";
const DESK_OF: &str = "sidebarDeskOf";

fn text(row: &RegistryRow, key: &str) -> Option<String> {
    row.fields
        .get(key)
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty())
        .map(str::to_owned)
}

fn created(row: &RegistryRow) -> i64 {
    row.fields
        .get("createdAt")
        .and_then(Value::as_i64)
        .unwrap_or(0)
}

impl RegistryDoc {
    pub(super) fn live_sidebar_desk(&self, id: &str) -> bool {
        self.overlay_row(DESKS, id)
            .is_some_and(|r| r.fields.get("deleted").and_then(Value::as_bool) != Some(true))
    }

    fn ordered_sidebar_desks(&self) -> Vec<(RegistryRow, Option<String>)> {
        let mut rows: Vec<_> = self
            .overlay_rows(DESKS)
            .into_iter()
            .filter(|row| row.fields.get("deleted").and_then(Value::as_bool) != Some(true))
            .map(|row| {
                let key = row
                    .fields
                    .get("orderKey")
                    .and_then(Value::as_str)
                    .filter(|key| valid_pin_order_key(key))
                    .map(str::to_owned);
                (row, key)
            })
            .collect();
        rows.sort_by(|(a, x), (b, y)| match (x, y) {
            (Some(x), Some(y)) => x.cmp(y).then(a.id.cmp(&b.id)),
            (Some(_), None) => std::cmp::Ordering::Less,
            (None, Some(_)) => std::cmp::Ordering::Greater,
            (None, None) => created(a).cmp(&created(b)).then(a.id.cmp(&b.id)),
        });
        rows
    }

    pub(super) fn sidebar_desks(&self) -> Vec<SidebarDesk> {
        self.ordered_sidebar_desks()
            .into_iter()
            .map(|(row, _)| SidebarDesk {
                title: text(&row, "title").unwrap_or_default(),
                project: text(&row, "project"),
                device: text(&row, "device"),
                cwd: text(&row, "cwd"),
                branch: text(&row, "branch"),
                created: created(&row),
                archived: row.fields.get("archived").and_then(Value::as_bool) == Some(true),
                id: row.id,
            })
            .collect()
    }

    pub(super) fn sidebar_desk_of(&self) -> BTreeMap<String, String> {
        self.overlay_rows(DESK_OF)
            .into_iter()
            .filter_map(|row| {
                let desk = text(&row, "desk")?;
                self.live_sidebar_desk(&desk).then_some((row.id, desk))
            })
            .collect()
    }

    pub(super) fn stale_sidebar_desk_of(&self, known: &HashSet<String>) -> Vec<String> {
        self.overlay_rows(DESK_OF)
            .into_iter()
            .filter(|row| text(row, "desk").is_some() && !known.contains(&row.id))
            .map(|row| row.id)
            .collect()
    }

    pub(super) fn live_sidebar_desk_ids(&self) -> Vec<String> {
        self.overlay_rows(DESKS)
            .into_iter()
            .filter(|row| row.fields.get("deleted").and_then(Value::as_bool) != Some(true))
            .map(|row| row.id)
            .collect()
    }

    fn create_sidebar_desk(&mut self, desk: &SidebarDesk) {
        let created = if desk.created > 0 {
            desk.created
        } else {
            Self::now_ms() / 1000
        };
        self.write(
            DESKS,
            &desk.id,
            OpKind::Upsert,
            fields([
                ("title", json!(desk.title)),
                ("project", json!(desk.project)),
                ("device", json!(desk.device)),
                ("cwd", json!(desk.cwd)),
                ("branch", json!(desk.branch)),
                ("createdAt", json!(created)),
                ("archived", json!(desk.archived)),
                ("deleted", json!(false)),
            ]),
        );
    }

    pub(super) fn write_sidebar_desk_of(&mut self, session: &str, desk: Option<&str>) {
        self.observe_sidebar_row(DESK_OF, session);
        self.write(
            DESK_OF,
            session,
            OpKind::Upsert,
            fields([("desk", json!(desk.unwrap_or_default()))]),
        );
    }

    pub(super) fn change_sidebar_desk(&mut self, change: &SidebarDeskChange) -> Result<(), DocError> {
        use SidebarDeskChange::*;
        let valid_id = |id: &str| {
            !id.is_empty()
                && id.len() <= 256
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_.:@/-".contains(&b))
                && id != "pinned"
        };
        let valid_title = |title: &str| title.chars().count() <= 200;
        let valid_desk = |desk: &SidebarDesk| {
            valid_id(&desk.id)
                && valid_title(&desk.title)
                && [&desk.project, &desk.device, &desk.cwd, &desk.branch]
                    .into_iter()
                    .flatten()
                    .all(|v| v.len() <= 4096)
        };
        let invalid = match change {
            Upsert { desk } => !valid_desk(desk),
            Rename { id, title } => !valid_id(id) || !valid_title(title),
            Archive { id, .. } | Delete { id } => !valid_id(id),
            Assign {
                session_id,
                desk_id,
            } => !valid_id(session_id) || desk_id.as_deref().is_some_and(|id| !valid_id(id)),
            Import { desks, desk_of } => {
                !desks.iter().all(valid_desk)
                    || !desk_of.iter().all(|(chat, desk)| valid_id(chat) && valid_id(desk))
            }
            Move { id, after, before } => [Some(id), after.as_ref(), before.as_ref()]
                .into_iter()
                .flatten()
                .any(|id| !valid_id(id)),
        };
        if invalid {
            return Err(DocError::Schema("Invalid workspace change".into()));
        }
        self.initialize_sidebar_pins();
        match change {
            Upsert { desk } => match self.overlay_row(DESKS, &desk.id) {
                // A deleted id is never revived; a live one only takes its new checkout.
                None => self.create_sidebar_desk(desk),
                Some(_) if self.live_sidebar_desk(&desk.id) => {
                    self.observe_sidebar_row(DESKS, &desk.id);
                    self.update_changed(
                        DESKS,
                        &desk.id,
                        fields([
                            ("project", json!(desk.project)),
                            ("device", json!(desk.device)),
                            ("cwd", json!(desk.cwd)),
                            ("branch", json!(desk.branch)),
                        ]),
                        |_, now, next| now == next,
                    );
                }
                Some(_) => {}
            },
            Rename { id, title } => {
                if self.live_sidebar_desk(id) {
                    self.observe_sidebar_row(DESKS, id);
                    self.write(DESKS, id, OpKind::Upsert, fields([("title", json!(title))]));
                }
            }
            Archive { id, archived } => {
                if self.live_sidebar_desk(id) {
                    self.observe_sidebar_row(DESKS, id);
                    self.write(
                        DESKS,
                        id,
                        OpKind::Upsert,
                        fields([("archived", json!(archived))]),
                    );
                }
            }
            Delete { id } => {
                self.observe_sidebar_row(DESKS, id);
                self.write(DESKS, id, OpKind::Upsert, fields([("deleted", json!(true))]));
            }
            Assign {
                session_id,
                desk_id,
            } => {
                if desk_id.as_deref().is_some_and(|id| !self.live_sidebar_desk(id)) {
                    return Err(DocError::Schema("Workspace no longer exists".into()));
                }
                if self.overlay_row(KIND_CHATS, session_id).is_none() {
                    return Err(DocError::Schema("Session no longer exists".into()));
                }
                self.write_sidebar_desk_of(session_id, desk_id.as_deref());
            }
            Import { desks, desk_of } => {
                for desk in desks {
                    if self.overlay_row(DESKS, &desk.id).is_none() {
                        self.create_sidebar_desk(desk);
                    }
                }
                for (chat, desk) in desk_of {
                    if self.overlay_row(DESK_OF, chat).is_none()
                        && self.live_sidebar_desk(desk)
                        && self.overlay_row(KIND_CHATS, chat).is_some()
                    {
                        self.write_sidebar_desk_of(chat, Some(desk));
                    }
                }
            }
            Move { id, after, before } => {
                if self.live_sidebar_desk(id) {
                    self.observe_sidebar_row(DESKS, id);
                    let desks = self
                        .ordered_sidebar_desks()
                        .into_iter()
                        .map(|(row, key)| (row.id, key))
                        .collect();
                    let (key, hlc) = self.place_among(DESKS, desks, id, after, before)?;
                    self.enqueue_ops(vec![RowOp {
                        kind: DESKS.into(),
                        id: id.clone(),
                        op: OpKind::Upsert,
                        set: Some(fields([("orderKey", json!(key))])),
                        hlc,
                        clocks: None,
                    }]);
                }
            }
        }
        Ok(())
    }
}
