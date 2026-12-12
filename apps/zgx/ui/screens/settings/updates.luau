local ds = require("@ds")
local search = require("@app/screens/settings/search")
local updates = require("@app/screens/shell/updates")

local M = {}

M.ID = "updates"
M.TITLE = "Updates"

search.index(M.ID, ui.t("settings.updates.title"), ui.t("settings.updates.terms"), {})

function M.view(): Node
	return ds.Settings.Page {
		title = ui.t("settings.updates.title"),
		description = ui.t("settings.updates.description"),
		ds.Settings.Section {
			updates.List {},
		},
	}
end

return M
