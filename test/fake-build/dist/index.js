// The modules of the stand-in build, for check-complete.mjs: two that store data, one that stores the server's own
// sessions, and one without tables.
const entry = () => ({});
const migrations = [{ id: "001" }];
exports.BLOCKS_TABLE = { id: "blocks-table", migrations, entry };
exports.STATES_TABLE = { id: "states-table", migrations, entry };
exports.CONFIDENTIAL_HOLDINGS = { id: "confidential-holdings", migrations, entry };
exports.ROUTES = { id: "routes", migrations: [], entry };
exports.coreEntry = entry;
