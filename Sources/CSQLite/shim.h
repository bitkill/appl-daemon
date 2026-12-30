// System sqlite3, so the daemon can read the Messages database in-process
// instead of shelling out. macOS ships it in the SDK; Linux needs sqlite-devel.
#include <sqlite3.h>
