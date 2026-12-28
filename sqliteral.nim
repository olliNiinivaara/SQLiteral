const SQLiteralVersion* = "7.0.0"

# (C) Olli Niinivaara, 2020-2026
# MIT Licensed

## A high level SQLite API with support for multi-threading, prepared statements,
## proper typing, zero-copy data paths, debugging, optimizing, backups, and more.
##
## Example
## =======
##
## .. code-block:: Nim
##
##
##  import sqliteral
##
##  const Schema = "CREATE TABLE IF NOT EXISTS Example(name TEXT NOT NULL, jsondata TEXT NOT NULL) STRICT"
##
##  type
##    SqlStatements = enum
##      Insert = """INSERT INTO Example (name, jsondata)
##       VALUES (json_extract(?, '$.name'), json_extract(?, '$.data'))"""
##      Select = "SELECT json_extract(jsondata, '$.array') FROM Example"
##
##    ExtraStatements = enum
##      Count = (2, "SELECT count(*) FROM Example")
##      # Statement ordinal values must be unique across all statements
##
##  let json = toDb("""{"name":"Alice", "data":{"info":"xxx", "array":["a","b","c"]}}""")
##
##  var db: SQLiteral
##  when not defined(release): db.setLogger(proc(db: SQLiteral, msg: string, code: int) = echo msg)
##
##  proc select() =
##    {.gcsafe.}:
##      for row in db.rows(Select): stdout.write(row.getString())
##
##  proc run() =
##    echo "inserting 10000 rows..."
##    db.transaction:
##      for i in 1 .. 10000: discard db.insert(Insert, json, json)
##
##    let count = db.getTheInt(Count)
##    echo "10000 more rows inserted."
##    echo "Press <Enter> to select from the all existing ", count, " rows in 4 parallel threads..."
##    discard stdin.readChar()
##
##    var thr: array[4, Thread[void]]
##    for i in 0..high(thr): createThread(thr[i], select)
##    joinThreads(thr)
##    stdout.flushFile()
##    echo "\nSelected " & $(4 * count) & " arrays."
##
##  db.openDatabase("ex.db", Schema)
##  run()
##  db.closeDatabase()
##
##
## Compiling with sqlite3.c
## ========================
##
## | First, sqlite3.c amalgamation must be on compiler search path.
## | You can extract it from a zip available at https://www.sqlite.org/download.html.
## | Then, `-d:staticSqlite`compiler option must be used.
##
## For your convenience, `-d:staticSqlite` triggers some useful SQLite compiler options,
## consult sqliteral source code or `about()` proc for details.
## These can be turned off with `-d:disableSqliteoptions` option.
##
## Statements in enum lists
## ========================
##
## SQLiteral prepares statements only once, and their ordinal value in their corresponding enum
## list is used internally for indexing. Therefore, if you use statements from more than
## one enum list, the enums in other lists must be explicitly given unique ordinal values. The
## example above demonstrates this, where value 2 is set for the Count statement (Insert and
## Select implicitly get the values 0 and 1).
##

when defined(staticSqlite): {.passL: "-lpthread".}
else:
  when defined(windows):
    when defined(nimOldDlls):
      const Lib = "sqlite3.dll"
    elif defined(cpu64):
      const Lib = "sqlite3_64.dll"
    else:
      const Lib = "sqlite3_32.dll"
  elif defined(macosx):
    const Lib = "libsqlite3(|.0).dylib"
  else:
    const Lib = "libsqlite3.so(|.0)"

when defined(staticSqlite) and not defined(disableSqliteoptions):
  {.passC: "-DSQLITE_DQS=0 -DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_SHARED_CACHE -DSQLITE_LIKE_DOESNT_MATCH_BLOBS".}
  {.passC: "-DSQLITE_ENABLE_JSON1 -DSQLITE_DEFAULT_MEMSTATUS=0 -DSQLITE_OMIT_PROGRESS_CALLBACK".}
  when defined(danger):
    {.passC: "-DSQLITE_USE_ALLOCA -DSQLITE_MAX_EXPR_DEPTH=0".}

import db_connector/sqlite3
export PStmt, errmsg, reset, step, finalize, SQLITE_ROW
import std/locks
import std/parsecfg
import std/tables
import std/options
from std/os import getFileSize
from std/syncio import writeFile
from std/strutils import strip, split, contains, replace, toLowerAscii, parseInt, startsWith, find

const
  NullCode* = -2147483647.int32
    ## Indicates null value in database, low(int32) + 1
  MaxStatements* {.intdefine.} = 200
    ## Compile time define pragma that limits amount of prepared statements
  MaxDatabases* {.intdefine.} = 2
    ## Compile time define pragma that limits amount of databases
  SqliteralErrorCode* = 10000
  SQLLoggingWarningCode* = -2


type
  SQLError* = ref object of CatchableError
    ## https://www.sqlite.org/rescode.html
    rescode*: int
    dbname*: string
    sql*: string

  SynchronousMode* = enum
    ## https://www.sqlite.org/pragma.html#pragma_synchronous
    syncOff, syncNormal, syncFull, syncExtra

  DbConfig* = object
    ## The new way to configure a database instance
    wal*: bool = true ## whether db is in wal mode, see https://www.sqlite.org/wal.html
    exclusive*: bool = true   ## whether other db connections are allowed
    foreignKeys*: bool = true ## https://www.sqlite.org/foreignkeys.html
    synchronous*: SynchronousMode = syncNormal
    maxKbSize* = 0 ## Maximum file size, 0 = unlimited
    walAutocheckpoint* = 1000 ## https://www.sqlite.org/c3ref/wal_autocheckpoint.html
    readonly*: bool = false ## if true, will open database in read-only mode
    busyTimeoutMs* = -1 ## https://www.sqlite.org/rescode.html#busy
    loadedConfigPaths*: seq[string]

  LifecycleState = enum
    lcClosed, lcOpen

  SQLiteral* = object
    sqlite*: PSqlite3
    dbname*: string
    backupsinprogress*: int
    index: int
    stmtToken: uint64
    config: ptr DbConfig
    lifecycle: LifecycleState
    transactionlock: Lock
    loggerproc: proc(sqliteral: SQLiteral, statement: string, errorcode: int) {.gcsafe, raises: [].}
    oncommitproc: proc(sqliteral: SQLiteral) {.gcsafe, raises: [].}
    maxparamloggedlen: int
    logStatements: bool
    Transaction: PStmt
    Commit: PStmt
    Rollback: PStmt

  DbValueKind = enum
    sqliteInteger,
    sqliteReal,
    sqliteText,
    sqliteBlob

  DbValue* = object
    ## | Represents a value in a SQLite database.
    ## | https://www.sqlite.org/datatype3.html
    ## | NULL values are not possible to avoid the billion-dollar mistake.
    case kind*: DbValueKind
    of sqliteInteger:
      intVal*: int64
    of sqliteReal:
      floatVal*: float64
    of sqliteText:
      textVal*: tuple[chararray: cstring, len: int32]
    of sqliteBlob:
      blobVal*: seq[byte] # TODO: support openArray[byte]

  StmtCacheEntry = object
    token: uint64
    stmt: PStmt

  StmtRecord = object
    stmt: PStmt
    ownerThread: int

  DbState = object
    used: bool
    token: uint64
    lock: Lock
    statements: seq[StmtRecord]

var
  emptyData: byte = 0
  openlock: Lock
  dbStates: array[MaxDatabases, DbState]
  slotUsed: array[MaxDatabases, bool]
  tokenCounter: uint64 = 0
  stmtCache {.threadvar.} : array[MaxDatabases * MaxStatements, StmtCacheEntry]
  activeTransactions {.threadvar.} : array[MaxDatabases, bool]
  disabledTransactions {.threadvar.} : array[MaxDatabases, bool]
  cleanupRegistered {.threadvar.} : bool
  defaultDbConfig = DbConfig()


initLock(openlock)
for i in 0 ..< MaxDatabases:
  initLock(dbStates[i].lock)


proc baseRescode(e: SQLError): int {.inline.} =
  if e.rescode == SqliteralErrorCode: e.rescode
  else: e.rescode and 0xFF

proc isBusy*(e: SQLError): bool {.inline.} = e.baseRescode == SQLITE_BUSY
proc isLocked*(e: SQLError): bool {.inline.} = e.baseRescode == SQLITE_LOCKED
proc isConstraint*(e: SQLError): bool {.inline.} = e.baseRescode == SQLITE_CONSTRAINT

proc `$`*[T: DbValue](val: T): string {.inline.} =
  case val.kind
  of sqliteInteger: result = $val.intVal
  of sqliteReal: result = $val.floatVal
  of sqliteText:
    result = newString(val.textVal.len.int)
    if val.textVal.len > 0 and val.textVal.chararray != nil:
      copyMem(addr result[0], val.textVal.chararray, val.textVal.len)
  of sqliteBlob:
    result = newString(val.blobVal.len)
    if val.blobVal.len > 0:
      copyMem(addr result[0], unsafeAddr val.blobVal[0], val.blobVal.len)

proc renderParam(value: DbValue): string {.inline.} =
  if value.kind == sqliteInteger and value.intVal == NullCode:
    result = "<NULL>"
  else:
    result = $value


proc isParamChar(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '$'}

const logEllipsis = "…"

proc clipParam(s: string, maxParamLen: int): string {.inline.} =
  if maxParamLen in 1 ..< s.len:
    if maxParamLen <= logEllipsis.len:
      s[0 ..< maxParamLen]
    else:
      s[0 ..< maxParamLen - logEllipsis.len] & logEllipsis
  else:
    s

proc formatSqlStatement(sql: string, params: openArray[string],
    maxParamLen = 0, squash = false): tuple[msg: string, code: int] =
  var nextParam = 1
  var highestParam = 0
  var missingAt = 0
  var named = initTable[string, int]()
  template addParam(idx: int, original: string) =
    if idx in 1 .. params.len:
      result.msg.add clipParam(params[idx - 1], maxParamLen)
    else:
      if missingAt == 0: missingAt = idx
      result.msg.add original
  template copyPast(terminator: char, searchFrom: int) =
    let at = find(sql, terminator, searchFrom)
    i = if at < 0: sql.len else: at + 1
    result.msg.add sql[start ..< i]
  var i = 0
  while i < sql.len:
    let start = i
    case sql[i]
    of ' ', '\t', '\n', '\r':
      if squash:
        while i < sql.len and sql[i] in {' ', '\t', '\n', '\r'}: inc i
        result.msg.add ' '
      else:
        result.msg.add sql[i]
        inc i
    of '\'', '"', '`':
      copyPast(sql[start], i + 1)
    of '[':
      copyPast(']', i + 1)
    of '-':
      if i + 1 < sql.len and sql[i + 1] == '-':
        copyPast('\n', i + 2)
      else:
        result.msg.add sql[i]
        inc i
    of '/':
      if i + 1 < sql.len and sql[i + 1] == '*':
        let at = find(sql, "*/", i + 2)
        i = if at < 0: sql.len else: at + 2
        result.msg.add sql[start ..< i]
      else:
        result.msg.add sql[i]
        inc i
    of '?':
      inc i
      let digitsStart = i
      var n = 0
      while i < sql.len and sql[i] in {'0'..'9'}:
        n = n * 10 + (ord(sql[i]) - ord('0'))
        inc i
      var idx: int
      if i > digitsStart:
        idx = n
        if idx >= nextParam: nextParam = idx + 1
      else:
        idx = nextParam
        inc nextParam
      if idx > highestParam: highestParam = idx
      addParam(idx, sql[start ..< i])
    of ':', '@', '$':
      if i + 1 < sql.len and isParamChar(sql[i + 1]):
        inc i
        while i < sql.len and isParamChar(sql[i]): inc i
        let name = sql[start ..< i]
        if name notin named:
          named[name] = nextParam
          inc nextParam
        let idx = named[name]
        if idx > highestParam: highestParam = idx
        addParam(idx, name)
      else:
        result.msg.add sql[i]
        inc i
    else:
      result.msg.add sql[i]
      inc i
  if params.len > highestParam:
    result.code = 1
    result.msg = $params.len & " is too many params for: " & sql
  elif missingAt != 0:
    result.code = 1
    result.msg.add " (param " & $missingAt & " missing)"

template logMessage(db: SQLiteral, msg: string, code: int = 0) =
  if db.loggerproc != nil:
    db.loggerproc(db, msg, code)

template logSql(db: SQLiteral, sql: string, code: int = 0) =
  if db.loggerproc != nil and db.logStatements:
    db.loggerproc(db, sql, code)

template logStatement(db: SQLiteral, sql: string, params: openArray[DbValue]) =
  if db.loggerproc != nil and db.logStatements:
    var rendered: seq[string]
    for p in params: rendered.add renderParam(p)
    let logged = formatSqlStatement(sql, rendered, db.maxparamloggedlen)
    db.loggerproc(db, logged.msg,
      if logged.code != 0: SQLLoggingWarningCode else: 0)

template checkRc*(db: SQLiteral, resultcode: int, sqlContext: string = "") =
  ## | Raises SQLError if resultcode notin SQLITE_OK, SQLITE_ROW, SQLITE_DONE
  ## | https://www.sqlite.org/rescode.html
  let checkRcCode{.gensym.} = resultcode
  if unlikely(checkRcCode != SQLITE_OK and checkRcCode != SQLITE_ROW and
      checkRcCode != SQLITE_DONE):
    let errormsg =
      if checkRcCode == SqliteralErrorCode: "Sqliteral error"
      elif db.sqlite != nil: $errmsg(db.sqlite)
      else: "SQLite error " & $checkRcCode
    logMessage(db, errormsg, checkRcCode)
    raise SQLError(msg: db.dbname & " " & errormsg, rescode: checkRcCode,
      dbname: db.dbname, sql: sqlContext)

template ensureOpen(db: SQLiteral) =
  if unlikely(db.lifecycle != lcOpen or db.sqlite == nil):
    logMessage(db, db.dbname & " database is not open", SqliteralErrorCode)
    raise SQLError(msg: db.dbname & " database is not open", rescode: SqliteralErrorCode,
      dbname: db.dbname)


{.warning[PtrToCstringConv]:off.}
proc emptyCString(): cstring {.inline.} = cast[cstring](addr emptyData)
{.warning[PtrToCstringConv]:on.}

proc toDb*(val: cstring, len = -1): DbValue {.inline.} =
  ## | Zero-copy view; nil is treated as empty and explicit len is unchecked.
  if val == nil: return DbValue(kind: sqliteText, textVal: (emptyCString(), 0))
  let n = if len == -1: val.len() else: len
  if n <= 0: DbValue(kind: sqliteText, textVal: (emptyCString(), 0))
  else: DbValue(kind: sqliteText, textVal: (val, int32(n)))

proc toDb*(val: cstring, first, last: int): DbValue {.inline.} =
  ## | Zero-copy slice; range is unchecked.
  let n = 1 + last - first
  if val == nil or n <= 0: DbValue(kind: sqliteText, textVal: (emptyCString(), 0))
  else: DbValue(kind: sqliteText, textVal: (cast[cstring](unsafeAddr(val[first])), int32(n)))

proc toDb*(val: string, len = -1): DbValue {.inline.} =
  ## | Zero-copy view; explicit len is unchecked.
  let n = if len == -1: val.len else: len
  if n <= 0: DbValue(kind: sqliteText, textVal: (emptyCString(), 0))
  else: DbValue(kind: sqliteText, textVal: (cstring(val), int32(n)))

proc toDb*(val: string, first, last: int): DbValue {.inline.} =
  ## | Zero-copy slice; range is unchecked.
  let n = 1 + last - first
  if n <= 0: DbValue(kind: sqliteText, textVal: (emptyCString(), 0))
  else: DbValue(kind: sqliteText, textVal: (cast[cstring](unsafeAddr(val[first])), int32(n)))

{.warning[PtrToCstringConv]:off.}
proc toDb*(val: openArray[char], len = -1): DbValue {.inline.} =
  ## | Zero-copy view; explicit len is unchecked.
  let n = if len == -1: val.len else: len
  if n <= 0 or val.len == 0: DbValue(kind: sqliteText, textVal: (emptyCString(), 0))
  else: DbValue(kind: sqliteText, textVal: (cstring(unsafeAddr val[0]), int32(n)))
{.warning[PtrToCstringConv]:on.}

proc toDb*[T: Ordinal](val: T): DbValue {.inline.} = DbValue(kind: sqliteInteger, intVal: val.int64)

proc toDb*[T: SomeFloat](val: T): DbValue {.inline.} = DbValue(kind: sqliteReal, floatVal: val.float64)

proc toDb*(val: seq[byte]): DbValue {.inline.} = DbValue(kind: sqliteBlob, blobVal: val)

proc toDb*[T: DbValue](val: T): DbValue {.inline.} = val


proc prepareSql*(db: SQLiteral, sql: cstring): PStmt {.inline.} =
  ## Prepares a cstring into an executable statement
  ensureOpen(db)
  let rc = prepare_v2(db.sqlite, sql, sql.len.cint, result, nil)
  if unlikely(rc != SQLITE_OK):
    let sqlString = $sql
    checkRc(db, rc, sqlString)
  return result


const SQLITE_OPEN_READONLY = 0x00000001.cint

when defined(staticSqlite):
  proc close_v2(db: PSqlite3): int32 {.cdecl, importc: "sqlite3_close_v2".}
  proc sqlite3_sql(stmt: PStmt): cstring {.cdecl, importc: "sqlite3_sql".}
  proc open_v2(filename: cstring, ppDb: var PSqlite3, flags: cint,
    zVfs: cstring): cint {.cdecl, importc: "sqlite3_open_v2".}
else:
  proc close_v2(db: PSqlite3): int32 {.cdecl, dynlib: Lib, importc: "sqlite3_close_v2".}
  proc sqlite3_sql(stmt: PStmt): cstring {.cdecl, dynlib: Lib, importc: "sqlite3_sql".}
  proc open_v2(filename: cstring, ppDb: var PSqlite3, flags: cint,
    zVfs: cstring): cint {.cdecl, dynlib: Lib, importc: "sqlite3_open_v2".}

proc sqlText(stmt: PStmt): string {.inline.} =
  let p = sqlite3_sql(stmt)
  if p != nil: $p else: ""

proc cleanupThreadStatements() {.gcsafe, raises: [].} =
  {.gcsafe.}:
    let tid = getThreadId()
    for i in 0 ..< MaxDatabases:
      var toFinalize: seq[PStmt]
      acquire(dbStates[i].lock)
      try:
        var j = 0
        while j < dbStates[i].statements.len:
          if dbStates[i].statements[j].ownerThread == tid:
            toFinalize.add dbStates[i].statements[j].stmt
            dbStates[i].statements[j] = dbStates[i].statements[^1]
            discard dbStates[i].statements.pop()
          else:
            inc j
      finally:
        release(dbStates[i].lock)
      for stmt in toFinalize:
        if stmt != nil: discard stmt.finalize()


proc getStatement(db: SQLiteral, statement: enum): PStmt =
  ensureOpen(db)
  let index = ord(statement)
  if unlikely(index < 0 or index >= MaxStatements):
    let problem = "Index " & $index & " of '" & $statement & "' larger than MaxStatements = " & $MaxStatements
    logMessage(db, problem, SqliteralErrorCode)
    raise SQLError(msg: db.dbname & " " & problem, rescode: SqliteralErrorCode, dbname: db.dbname, sql: $statement)
  let slot = db.index * MaxStatements + index
  if likely(stmtCache[slot].stmt != nil and stmtCache[slot].token == db.stmtToken):
    return stmtCache[slot].stmt
  if unlikely(db.index < 0 or db.index >= MaxDatabases):
    raise SQLError(msg: db.dbname & " database is not open", rescode: SqliteralErrorCode,
      dbname: db.dbname, sql: $statement)
  var active: bool
  acquire(dbStates[db.index].lock)
  try:
    active = dbStates[db.index].used and
      dbStates[db.index].token == db.stmtToken and db.sqlite != nil
  finally:
    release(dbStates[db.index].lock)
  if unlikely(not active):
    logMessage(db, db.dbname & " database is not open", SqliteralErrorCode)
    raise SQLError(msg: db.dbname & " database is not open", rescode: SqliteralErrorCode,
      dbname: db.dbname, sql: $statement)
  let sql = $statement
  var prepared: PStmt
  checkRc(db, prepare_v2(db.sqlite, sql.cstring, sql.len.cint, prepared, nil), sql)
  var accepted = false
  acquire(dbStates[db.index].lock)
  try:
    if dbStates[db.index].used and dbStates[db.index].token == db.stmtToken:
      dbStates[db.index].statements.add StmtRecord(stmt: prepared, ownerThread: getThreadId())
      accepted = true
  finally:
    release(dbStates[db.index].lock)
  if unlikely(not accepted):
    if prepared != nil: discard prepared.finalize()
    logMessage(db, db.dbname & " database is not open", SqliteralErrorCode)
    raise SQLError(msg: db.dbname & " database is not open", rescode: SqliteralErrorCode,
      dbname: db.dbname, sql: sql)
  stmtCache[slot] = StmtCacheEntry(token: db.stmtToken, stmt: prepared)
  if not cleanupRegistered:
    cleanupRegistered = true
    onThreadDestruction(proc () {.gcsafe, raises: [].} = cleanupThreadStatements())
  logSql(db, "Prepared for thread " & $getThreadId() & ": " & sql, -1)
  return prepared


proc bindParamsImpl(sql: PStmt, params: openArray[DbValue], transient: static bool): int {.inline.} =
  discard clear_bindings(sql)
  var idx = 1.int32
  for value in params:
    case value.kind
    of sqliteInteger:
      result = bind_int64(sql, idx, value.intVal)
    of sqliteReal:
      result = bind_double(sql, idx, value.floatVal)
    of sqliteText:
      let p = if value.textVal.len > 0 and value.textVal.chararray != nil:
        value.textVal.chararray
      else:
        emptyCString()
      when transient:
        result = bind_text(sql, idx, p, value.textVal.len, SQLITE_TRANSIENT)
      else:
        result = bind_text(sql, idx, p, value.textVal.len, SQLITE_STATIC)
    of sqliteBlob:
      let p = if value.blobVal.len > 0:
        cast[pointer](unsafeAddr value.blobVal[0])
      else:
        cast[pointer](addr emptyData)
      when transient:
        result = bind_blob(sql, idx.int32, p, value.blobVal.len.int32, SQLITE_TRANSIENT)
      else:
        result = bind_blob(sql, idx.int32, p, value.blobVal.len.int32, SQLITE_STATIC)
    if result != SQLITE_OK:
      discard clear_bindings(sql)
      return
    idx.inc
  result = SQLITE_OK

proc bindParamsStatic(sql: PStmt, params: openArray[DbValue]): int {.inline.} =
  bindParamsImpl(sql, params, false)

proc bindParams*(sql: PStmt, params: varargs[DbValue]): int {.inline.} =
  ## Binds parameters, copying TEXT/BLOB data so the caller need not keep buffers alive.
  bindParamsImpl(sql, params, true)


proc doLog*(db: SQLiteral, statement: string, params: varargs[DbValue, toDb]) {.inline.} =
  ## Logs a raw message, or a parameterized SQL statement when params are given.
  if db.loggerproc == nil: return
  if params.len == 0:
    db.loggerproc(db, statement, 0)
  elif db.logStatements:
    var rendered: seq[string]
    for p in params: rendered.add renderParam(p)
    let logged = formatSqlStatement(statement, rendered, db.maxparamloggedlen)
    db.loggerproc(db, logged.msg,
      if logged.code != 0: SQLLoggingWarningCode else: 0)


#-----------------------------------------------------------------------------------------------------------

proc getInt*(prepared: PStmt, col: int32 = 0): int64 {.inline.} =
  ## Returns value of INTEGER -type column at given column index as int64
  return column_int64(prepared, col)


proc getInt32*(prepared: PStmt, col: int32 = 0): int32 {.inline.} =
  ## Returns value of INTEGER -type column at given column index as int32
  return column_int(prepared, col)


proc getTextCopy(prepared: PStmt, col: int32): string {.inline.} =
  let text = column_text(prepared, col)
  let bytes = column_bytes(prepared, col)
  result = newString(bytes)
  if bytes > 0 and text != nil:
    copyMem(addr result[0], text, bytes)


proc getString*(prepared: PStmt, col: int32 = 0): string {.inline.} =
  ## Returns value of TEXT -type column at given column index as string, preserving embedded NUL bytes.
  return getTextCopy(prepared, col)


proc getCString*(prepared: PStmt, col: int32 = 0): cstring {.inline.} =
  ## | Returns value of TEXT -type column at given column index as cstring.
  ## | Zero-copy and truncates at NUL; result is not available after cursor movement or statement reset.
  return column_text(prepared, col)


proc getFloat*(prepared: PStmt, col: int32 = 0): float64 {.inline.} =
  ## Returns value of REAL -type column at given column index
  return column_double(prepared, col)


proc getSeq*(prepared: PStmt, col: int32 = 0): seq[byte] {.inline.} =
  ## Returns value of BLOB -type column at given column index
  let blob = column_blob(prepared, col)
  let bytes = column_bytes(prepared, col)
  result = newSeq[byte](bytes)
  if bytes != 0: copyMem(addr(result[0]), blob, bytes)


proc getAsStrings*(prepared: PStmt): seq[string] =
  ## Returns values of all result columns as a sequence of strings.
  ## This proc is mainly useful for debugging purposes.
  let columncount = column_count(prepared)
  for col in 0 ..< columncount: result.add(getTextCopy(prepared, col))


iterator rows*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb]): PStmt =
  ## Iterates over the query results
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  defer: discard sqlite3.reset(s)
  checkRc(db, bindParamsStatic(s, params), $statement)
  while true:
    let rc = step(s)
    checkRc(db, rc, $statement)
    if rc != SQLITE_ROW: break
    yield s


iterator rows*(db: SQLiteral, pstatement: Pstmt, params: varargs[DbValue, toDb]): PStmt =
  ## Iterates over the query results
  ensureOpen(db)
  logStatement(db, sqlText(pstatement), params)
  defer: discard sqlite3.reset(pstatement)
  checkRc(db, bindParamsStatic(pstatement, params), sqlText(pstatement))
  while true:
    let rc = step(pstatement)
    checkRc(db, rc, sqlText(pstatement))
    if rc != SQLITE_ROW: break
    yield pstatement


proc getTheInt*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb]): int64 {.inline.} =
  ## | Executes query and returns value of INTEGER -type column at column index 0 of first result row.
  ## | If query does not return any rows, returns NullCode.
  ## | Automatically resets the statement.
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  defer: discard sqlite3.reset(s)
  checkRc(db, bindParamsStatic(s, params), $statement)
  let rc = step(s)
  checkRc(db, rc, $statement)
  if rc == SQLITE_ROW: s.getInt(0) else: NullCode


proc getTheInt32*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb]): int32 {.inline.} =
  ## Same as getTheInt, but returns value as int32
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  defer: discard sqlite3.reset(s)
  checkRc(db, bindParamsStatic(s, params), $statement)
  let rc = step(s)
  checkRc(db, rc, $statement)
  if rc == SQLITE_ROW: s.getInt32(0) else: NullCode


proc getTheInt*(db: SQLiteral, s: string): int64 {.inline.} =
  ## | Dynamically prepares, executes and finalizes given query and returns value of INTEGER -type
  ## column at column index 0 of first result row.
  ## | If query does not return any rows, returns NullCode.
  ## | For security and performance reasons, this proc should be used with caution.
  ensureOpen(db)
  logSql(db, s, 0)
  let query = db.prepareSql(s)
  try:
    let rc = step(query)
    checkRc(db, rc, s)
    result = if rc == SQLITE_ROW: query.getInt(0) else: NullCode
  finally:
    discard finalize(query)


proc getTheInt32*(db: SQLiteral, s: string): int32 {.inline.} =
  ## Same as getTheInt, but returns value as int32
  ensureOpen(db)
  logSql(db, s, 0)
  let query = db.prepareSql(s)
  try:
    let rc = step(query)
    checkRc(db, rc, s)
    result = if rc == SQLITE_ROW: query.getInt32(0) else: NullCode
  finally:
    discard finalize(query)


proc getTheString*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb]): string {.inline.} =
  ## | Executes query and returns value of TEXT -type column at column index 0 of first result row.
  ## | If query does not return any rows, returns empty string.
  ## | Automatically resets the statement.
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  defer: discard sqlite3.reset(s)
  checkRc(db, bindParamsStatic(s, params), $statement)
  let rc = step(s)
  checkRc(db, rc, $statement)
  if rc == SQLITE_ROW: return s.getString(0)


proc getTheString*(db: SQLiteral, s: string): string {.inline.} =
  ## | Dynamically prepares, executes and finalizes given query and returns value of TEXT -type
  ## column at column index 0 of first result row.
  ## | If query does not return any rows, returns empty string.
  ## | For security and performance reasons, this proc should be used with caution.
  ensureOpen(db)
  logSql(db, s, 0)
  let query = db.prepareSql(s)
  try:
    let rc = step(query)
    checkRc(db, rc, s)
    result = if rc == SQLITE_ROW: query.getString(0) else: ""
  finally:
    discard finalize(query)


proc getLastInsertRowid*(db: SQLiteral): int64 {.inline.} =
  ## https://www.sqlite.org/c3ref/last_insert_rowid.html
  ensureOpen(db)
  return db.sqlite.last_insert_rowid()


proc rowExists*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb]): bool {.inline.} =
  ## Returns true if query returns any rows
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  defer: discard sqlite3.reset(s)
  checkRc(db, bindParamsStatic(s, params), $statement)
  let rc = step(s)
  checkRc(db, rc, $statement)
  return rc == SQLITE_ROW


proc rowExists*(db: SQLiteral, sql: string): bool {.inline.} =
  ## | Returns true if query returns any rows.
  ## | For security reasons, this proc should be used with caution.
  ensureOpen(db)
  logSql(db, sql, 0)
  let preparedstatement = db.prepareSql(sql.cstring)
  defer: discard finalize(preparedstatement)
  let rc = step(preparedstatement)
  checkRc(db, rc, sql)
  return rc == SQLITE_ROW


template withRow*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb], row, body: untyped) =
  ## | Executes given statement.
  ## | Name for the prepared statement is given with row parameter.
  ## | The code block will be executed only if query returns a row.
  ## **Example:**
  ##
  ## .. code-block:: Nim
  ##
  ##  var testresult = -1.int32
  ##  db.withRow(SomeSelectStatement, columnname, nameforresultrow):
  ##    testresult = nameforresultrow.getInt32(columnnindex)
  ##  return testresult == 100
  ensureOpen(db)
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  try:
    checkRc(db, bindParamsStatic(s, params), $statement)
    let rc = step(s)
    checkRc(db, rc, $statement)
    if rc == SQLITE_ROW:
      var row {.inject.} = s
      body
  finally:
    discard reset(s)


template withRowOr*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb], row, body1, body2: untyped) =
  ## | Executes given statement.
  ## | Name for the prepared statement is given with row parameter.
  ## | First block will be executed if query returns a row, otherwise the second block.
  ensureOpen(db)
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  try:
    checkRc(db, bindParamsStatic(s, params), $statement)
    let rc = step(s)
    checkRc(db, rc, $statement)
    if rc == SQLITE_ROW:
      var row {.inject.} = s
      body1
    else: body2
  finally:
    discard sqlite3.reset(s)


template withRow*(db: SQLiteral, sql: string, row, body: untyped) =
  ## | Dynamically prepares and finalizes an sql query.
  ## | Name for the resulting prepared statement is given with row parameter.
  ## | The code block will be executed only if query returns a row.
  ## | For security and performance reasons, this proc should be used with caution.
  ensureOpen(db)
  let sqlText = sql
  logSql(db, sqlText, 0)
  let preparedstatement = prepareSql(db, sqlText.cstring)
  try:
    let rc = step(preparedstatement)
    checkRc(db, rc, sqlText)
    if rc == SQLITE_ROW:
      var row {.inject.} = preparedstatement
      body
  finally:
    discard finalize(preparedstatement)


template withRowOr*(db: SQLiteral, sql: string, row, body1, body2: untyped) =
  ## | Dynamically prepares and finalizes an sql query.
  ## | Name for the resulting prepared statement is given with row parameter.
  ## | First block will be executed if query returns a row, otherwise the second block.
  ## | For security and performance reasons, this proc should be used with caution.
  ## **Example:**
  ##
  ## .. code-block:: Nim
  ##
  ##  db.withRowOr("SELECT (1) FROM sqlite_master", rowname):
  ##    echo "database has some tables because first column = ", rowname.getInt(0)
  ##  do:
  ##    echo "we have a fresh database"
  ##
  ensureOpen(db)
  let sqlText = sql
  logSql(db, sqlText, 0)
  let preparedstatement = prepareSql(db, sqlText.cstring)
  try:
    let rc = step(preparedstatement)
    checkRc(db, rc, sqlText)
    if rc == SQLITE_ROW:
      var row {.inject.} = preparedstatement
      body1
    else: body2
  finally:
    discard finalize(preparedstatement)

#-----------------------------------------------------------------------------------------------------------

proc exec*(db: SQLiteral, pstatement: Pstmt, params: varargs[DbValue, toDb]) {.inline.} =
  ## Executes given prepared statement
  ensureOpen(db)
  logStatement(db, sqlText(pstatement), params)
  defer: discard sqlite3.reset(pstatement)
  checkRc(db, bindParamsStatic(pstatement, params), sqlText(pstatement))
  checkRc(db, step(pstatement), sqlText(pstatement))


proc exec*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb]) {.inline.} =
  ## Executes given statement
  ensureOpen(db)
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  defer: discard sqlite3.reset(s)
  checkRc(db, bindParamsStatic(s, params), $statement)
  checkRc(db, step(s), $statement)


proc exes*(db: SQLiteral, sql: string) =
  ## | Prepares, executes and finalizes given semicolon-separated sql statements.
  ## | For security and performance reasons, this proc should be used with caution.
  ensureOpen(db)
  logSql(db, sql, -1)
  var errormsg: cstring
  let rescode = sqlite3.exec(db.sqlite, sql.cstring, nil, nil, errormsg)
  if rescode != 0:
    var error: string
    if errormsg != nil:
      error = $errormsg
      free(errormsg)
    logMessage(db, error, rescode)
    raise SQLError(msg: db.dbname & " " & $rescode & " " & error, rescode: rescode,
      dbname: db.dbname, sql: sql)


proc insert*(db: SQLiteral, statement: enum, params: varargs[DbValue, toDb]): int64 {.inline.} =
  ## | Executes given statement and, if succesful, returns db.getLastinsertRowid().
  ## | If not succesful, returns NullCode.
  ensureOpen(db)
  logStatement(db, $statement, params)
  let s = db.getStatement(statement)
  defer: discard sqlite3.reset(s)
  checkRc(db, bindParamsStatic(s, params), $statement)
  let rc = step(s)
  checkRc(db, rc, $statement)
  result =
    if rc == SQLITE_DONE: db.getLastinsertRowid()
    else: NullCode


proc quoteIdentifier(name: string): string =
  if name.len == 0:
    raise newException(ValueError, "Identifier must not be empty")
  result = newStringOfCap(name.len + 2)
  result.add '"'
  for c in name:
    if c == '\0':
      raise newException(ValueError, "Identifier must not contain NUL")
    if c == '"':
      result.add '"'
      result.add '"'
    else:
      result.add c
  result.add '"'

proc update*(db: SQLiteral, sql: string, column: string, newvalue: DbValue, where: DbValue) =
  ## | Dynamically constructs, prepares, executes and finalizes given update query.
  ## | Update must target one column and WHERE -clause must contain one value.
  ## | The column name is validated/quoted; `sql` still must be trusted.
  ## | For security and performance reasons, this proc should be used with caution.
  ensureOpen(db)
  let update = sql.replace("Column", quoteIdentifier(column))
  var pstmt: PStmt
  logSql(db, update & " (" & $newvalue & ", " & $where & ")", 0)
  checkRc(db, prepare_v2(db.sqlite, update.cstring, update.len.cint, pstmt, nil), update)
  try:
    db.exec(pstmt, newvalue, where)
  finally:
    discard pstmt.finalize()


proc columnExists*(db: SQLiteral, table: string, column: string): bool =
  ## Returns true if given column exists in given table
  ensureOpen(db)
  result = false
  const sql = "SELECT count(*) FROM pragma_table_info(?) WHERE name = ?"
  logSql(db, sql, 0)
  let pstmt = db.prepareSql(sql.cstring)
  try:
    checkRc(db, bindParamsStatic(pstmt, [toDb(table), toDb(column)]), sql)
    let rc = step(pstmt)
    checkRc(db, rc, sql)
    if rc == SQLITE_ROW: result = pstmt.getInt(0) == 1
  finally:
    discard sqlite3.reset(pstmt)
    discard pstmt.finalize()


template transaction*(db: var SQLiteral, body: untyped) =
  ## | Every write to database must happen inside some transaction.
  ## | Groups of reads must be wrapped in same transaction if mutual consistency required.
  ## | In WAL mode (the default), independent reads must NOT be wrapped in transaction to allow parallel processing.
  ensureOpen(db)
  if activeTransactions[db.index]:
    raise newException(ValueError, "Nested transactions are not supported")
  if disabledTransactions[db.index]:
    raise newException(ValueError, "Cannot start a transaction while transactions are disabled")
  acquire(db.transactionlock)
  var transactionActive = false
  var transactionFailed = false
  var transactionFailure: ref Exception = nil
  try:
    exec(db, db.Transaction)
    transactionActive = true
    activeTransactions[db.index] = true
    logMessage(db, "--- BEGIN TRANSACTION", 0)
    try:
      body
    except Exception as ex:
      transactionFailed = true
      transactionFailure = ex
  finally:
    try:
      if transactionActive:
        if transactionFailed:
          try:
            exec(db, db.Rollback)
            logMessage(db, "--- ROLLBACK", 0)
          except Exception as rollbackEx:
            logMessage(db, "--- ROLLBACK FAILED: " & rollbackEx.msg, SqliteralErrorCode)
        else:
          try:
            exec(db, db.Commit)
          except Exception as commitEx:
            try:
              exec(db, db.Rollback)
              logMessage(db, "--- ROLLBACK", 0)
            except Exception as rollbackEx:
              logMessage(db, "--- ROLLBACK FAILED: " & rollbackEx.msg, SqliteralErrorCode)
            raise commitEx
          logMessage(db, "--- COMMIT", 0)
          if db.oncommitproc != nil: db.oncommitproc(db)
    finally:
      if transactionActive:
        activeTransactions[db.index] = false
      release(db.transactionlock)
  if transactionFailure != nil:
    raise transactionFailure


template transactionsDisabled*(db: var SQLiteral, body: untyped) =
  ## Executes `body` in between transactions (ie. does not start transaction, but transactions are blocked during this operation).
  ensureOpen(db)
  if activeTransactions[db.index]:
    raise newException(ValueError, "Cannot disable transactions inside a transaction")
  if disabledTransactions[db.index]:
    raise newException(ValueError, "Transactions are already disabled")
  acquire(db.transactionlock)
  disabledTransactions[db.index] = true
  try:
    logMessage(db, "--- TRANSACTIONS DISABLED", 0)
    body
  finally:
    try:
      logMessage(db, "--- TRANSACTIONS ENABLED", 0)
    finally:
      disabledTransactions[db.index] = false
      release(db.transactionlock)


proc isIntransaction*(db: SQLiteral): bool {.inline.} =
  if db.lifecycle != lcOpen or db.index < 0 or db.index >= MaxDatabases: return false
  return activeTransactions[db.index]

proc setLogger*(db: var SQLiteral, logger: proc(sqliteral: SQLiteral, statement: string, code: int)
 {.gcsafe, raises: [].}, paramtruncat = 50, logStatements = true) =
  ## Set callback procedure to gather all executed statements with their parameters.
  ##
  ## If code == SqliteralErrorCode, log concerns internal sqliteral error.
  ##
  ## If code == SQLLoggingWarningCode, log concerns parameter/placeholder mismatch.
  ##
  ## If code > 0, log concerns sqlite error with error code in question.
  ##
  ## If code == 0, log concerns normal operation.
  ##
  ## If code == -1, log is mainly for debugging purposes.
  ##
  ## Paramtruncat limits the maximum log length of parameters in bytes so that long inputs won't
  ## clutter logs. Value < 1 disables truncation.
  ##
  ## If logStatements is false, normal SQL statement logs and prepared-statement debug logs are
  ## skipped; errors and status messages are still logged.
  ##
  ## You can use the same logger for multiple sqliterals, the caller is also given as parameter.
  db.maxparamloggedlen = paramtruncat
  db.logStatements = logStatements
  db.loggerproc = logger


proc setOnCommitCallback*(db: var SQLiteral, oncommit: proc(sqliteral: SQLiteral) {.gcsafe, raises: [].}) =
  ## Set callback procedure that is triggered inside transaction proc, when commit to database has been executed.
  db.oncommitproc = oncommit

# -------------------------------------------------------------------------------------------------------------

const DefaultMaxPageCount = 1073741823'i64

proc validateDbConfig(cfg: DbConfig) =
  if cfg.maxKbSize < 0:
    raise newException(ValueError, "maxKbSize must be >= 0")
  if cfg.walAutocheckpoint < -1:
    raise newException(ValueError, "walAutocheckpoint must be >= -1")
  if cfg.busyTimeoutMs < -1:
    raise newException(ValueError, "busyTimeoutMs must be >= -1")

proc applySynchronous(db: SQLiteral, mode: SynchronousMode) =
  case mode
  of syncOff: db.exes("PRAGMA synchronous = OFF")
  of syncNormal: db.exes("PRAGMA synchronous = NORMAL")
  of syncFull: db.exes("PRAGMA synchronous = FULL")
  of syncExtra: db.exes("PRAGMA synchronous = EXTRA")

proc queryPragmaText(db: SQLiteral, sql: string): string =
  var stmt: PStmt
  checkRc(db, prepare_v2(db.sqlite, sql.cstring, sql.len.cint, stmt, nil), sql)
  try:
    let rc = step(stmt)
    checkRc(db, rc, sql)
    if rc == SQLITE_ROW: result = stmt.getString(0)
  finally:
    discard finalize(stmt)

proc setJournalMode(db: SQLiteral, wal: bool) =
  let requested = if wal: "WAL" else: "PERSIST"
  let got = db.queryPragmaText("PRAGMA journal_mode = " & requested)
  if db.dbname != ":memory:" and got.toLowerAscii != requested.toLowerAscii:
    let msg = db.dbname & " could not set journal_mode to " & requested & " (got " & got & ")"
    logMessage(db, msg, SqliteralErrorCode)
    raise SQLError(msg: msg, rescode: SqliteralErrorCode,
      dbname: db.dbname, sql: "PRAGMA journal_mode = " & requested)

proc applyConnectionPragmas(db: var SQLiteral) =
  let cfg = db.config[]
  let effectiveExclusive = cfg.exclusive and not cfg.readonly
  if not cfg.readonly:
    db.exes("PRAGMA encoding = 'UTF-8'")
  if effectiveExclusive: db.exes("PRAGMA locking_mode = EXCLUSIVE")
  else: db.exes("PRAGMA locking_mode = NORMAL")
  if cfg.foreignKeys: db.exes("PRAGMA foreign_keys = ON")
  else: db.exes("PRAGMA foreign_keys = OFF")
  applySynchronous(db, cfg.synchronous)
  if not cfg.readonly:
    setJournalMode(db, cfg.wal)
    if cfg.maxKbSize > 0:
      let pagesize = db.getTheInt("PRAGMA page_size")
      db.exes("PRAGMA max_page_count = " & $((cfg.maxKbSize * 1024) div pagesize))
    else:
      db.exes("PRAGMA max_page_count = " & $DefaultMaxPageCount)
  if cfg.busyTimeoutMs >= 0:
    db.exes("PRAGMA busy_timeout = " & $cfg.busyTimeoutMs)
  if not cfg.readonly and cfg.walAutocheckpoint >= 0:
    db.exes("PRAGMA wal_autocheckpoint = " & $cfg.walAutocheckpoint)


proc allocateDbSlot(db: var SQLiteral) =
  withLock(openlock):
    for i in 0 ..< MaxDatabases:
      if not slotUsed[i]:
        slotUsed[i] = true
        inc tokenCounter
        db.index = i
        db.stmtToken = tokenCounter
        return
    raiseAssert("Cannot open more than " & $MaxDatabases & " databases. Increase the MaxDatabases intdefine.")

proc nextDbToken(db: var SQLiteral) =
  withLock(openlock):
    inc tokenCounter
    db.stmtToken = tokenCounter

proc activateDbState(db: SQLiteral) =
  acquire(dbStates[db.index].lock)
  try:
    dbStates[db.index].used = true
    dbStates[db.index].token = db.stmtToken
    dbStates[db.index].statements.setLen(0)
  finally:
    release(dbStates[db.index].lock)

proc takeDbStatements(db: var SQLiteral): seq[StmtRecord] =
  result = @[]
  if db.index < 0 or db.index >= MaxDatabases: return
  acquire(dbStates[db.index].lock)
  try:
    result = dbStates[db.index].statements
    dbStates[db.index].statements = @[]
    dbStates[db.index].used = false
    dbStates[db.index].token = 0
  finally:
    release(dbStates[db.index].lock)
  db.stmtToken = 0

proc finalizeRecords(records: seq[StmtRecord]) =
  for rec in records:
    if rec.stmt != nil: discard rec.stmt.finalize()

proc freeDbSlot(db: SQLiteral) =
  if db.index < 0 or db.index >= MaxDatabases: return
  withLock(openlock):
    slotUsed[db.index] = false


proc openDatabaseImpl(db: var SQLiteral, dbname: string, schemas: openArray[string],
 cfg: DbConfig, ignorableschemaerrors: openArray[string]) =
  doAssert(compileOption("threads"))
  doAssert(defined(gcDestructors), "--mm:arc or --mm:atomicArc or --mm:orc required")

  doAssert dbname != ""
  if db.lifecycle == lcOpen:
    raise newException(ValueError, "Database is already open")
  # A closed database keeps its configuration: when the caller does not
  # provide a configuration, the kept one is reused so the close/open pair
  # is idempotent without regiving cfg.
  let effectiveCfg =
    if db.config != nil and cfg == defaultDbConfig: db.config[] else: cfg
  validateDbConfig(effectiveCfg)
  db.dbname = dbname
  db.sqlite = nil
  db.Transaction = nil
  db.Commit = nil
  db.Rollback = nil
  db.backupsinprogress = 0
  db.stmtToken = 0
  db.lifecycle = lcClosed
  allocateDbSlot(db)
  if db.config == nil:
    db.config = cast[ptr DbConfig](alloc0(sizeof(DbConfig)))
  db.config[] = effectiveCfg
  activateDbState(db)
  initLock(db.transactionlock)
  var opened = false
  try:
    if not db.config.readonly: db.checkRc(open(dbname, db.sqlite))
    else: db.checkRc(open_v2(dbname, db.sqlite, SQLITE_OPEN_READONLY, nil))
    opened = true
    db.lifecycle = lcOpen
    applyConnectionPragmas(db)
    if not cfg.readonly:
      for schema in schemas:
        try: db.exes(schema)
        except:
          var ignorable = false
          for ignorableerror in ignorableschemaerrors:
            if ignorableerror == "*" or getCurrentExceptionMsg().contains(ignorableerror): (ignorable = true; break)
          if not ignorable: raise
    db.Transaction = db.prepareSql("BEGIN IMMEDIATE".cstring)
    db.Commit = db.prepareSql("COMMIT".cstring)
    db.Rollback = db.prepareSql("ROLLBACK".cstring)
    logMessage(db, db.dbname & " opened", -1)
  except:
    db.lifecycle = lcClosed
    try:
      if db.Transaction != nil:
        discard db.Transaction.finalize()
        db.Transaction = nil
      if db.Commit != nil:
        discard db.Commit.finalize()
        db.Commit = nil
      if db.Rollback != nil:
        discard db.Rollback.finalize()
        db.Rollback = nil
      finalizeRecords(takeDbStatements(db))
      if opened and db.sqlite != nil:
        let rc = close(db.sqlite)
        if rc != SQLITE_OK: discard close_v2(db.sqlite)
        db.sqlite = nil
    except:
      discard
    db.Transaction = nil
    db.Commit = nil
    db.Rollback = nil
    db.stmtToken = 0
    if db.config != nil:
      db.config[].loadedConfigPaths = @[]
      dealloc(db.config)
      db.config = nil
    deinitLock(db.transactionlock)
    freeDbSlot(db)
    db.index = -1
    db.lifecycle = lcClosed
    db.backupsinprogress = 0
    raise


proc openDatabase*(db: var SQLiteral, dbname: string, schemas: openArray[string],
 maxKbSize = 0, wal = true, exclusive = true, ignorableschemaerrors: openArray[string] = @["duplicate column name", "no such column"]) =
  ## The old way to open a database, prefer the config-based alternatives
  let cfg = DbConfig(
    wal: wal,
    exclusive: exclusive,
    foreignKeys: true,
    synchronous: if wal: syncNormal else: syncFull,
    maxKbSize: maxKbSize,
    walAutocheckpoint: -1,
    readonly: false,
    busyTimeoutMs: -1)
  openDatabaseImpl(db, dbname, schemas, cfg, ignorableschemaerrors)


proc openDatabase*(db: var SQLiteral, dbname: string, schemas: openArray[string],
 cfg: DbConfig = defaultDbConfig, ignorableschemaerrors: openArray[string] = @["duplicate column name", "no such column"]) =
  ## Opens a database using the given `DbConfig`.
   ##
   ## If dbname is not a path, current working directory will be used.
   ##
   ## `ignorableschemaerrors` is a list of error message snippets for sql errors that are to be ignored.
   ## If a clause may error, it must be given in a separate schema as its unique clause.
   ## If * is given as ignorable error, it means that all errors will be ignored.
   ##
   ## Note that by default, "duplicate column name" (ADD COLUMN) and "no such column" (DROP COLUMN) -errors will be ignored.
   ## Example below.
   ##
   ## .. code-block:: Nim
   ##
   ##  # nim r -d:Maxdatabases=4 example.nim
   ##  import sqliteral
   ##
   ##  const
   ##    Schema1 = "CREATE TABLE IF NOT EXISTS Example(data TEXT NOT NULL) STRICT"
   ##    Schema2 = "this is crap"
   ##    Schema3 = "ALTER TABLE Example ADD COLUMN newcolumn TEXT"
   ##    Schema4 = "ALTER TABLE Example ADD COLUMN newcolumn TEXT"
   ##
   ##  var db1, db2, db3: SQLiteral
   ##
   ##  proc logger(db: SQLiteral, msg: string, code: int) = echo msg
   ##  db1.setLogger(logger); db2.setLogger(logger); db3.setLogger(logger)
   ##
   ##  # this will succeed because extra ADD COLUMNs are ignored:
   ##  db1.openDatabase("example1.db", [Schema1, Schema3, Schema4]); db1.close()
   ##
   ##  # this will succeed because suitable ignorableschemaerrors are given:
   ##  db2.openDatabase("example2.db", [Schema1, Schema2],
   ##    ignorableschemaerrors = ["""this": syntax error"""]); db2.close()
   ##
   ##  # this will succeed because all schema errors are ignored:
   ##  db3.openDatabase("example1.db", [Schema1, Schema2, Schema3],
   ##    ignorableschemaerrors = ["*"]); db3.close()
   ##
   ##  # this will fail because Schema 2 has syntax error:
   ##  db1.openDatabase("example1.db", [Schema1, Schema2])
   ##

  openDatabaseImpl(db, dbname, schemas, cfg, ignorableschemaerrors)

proc openDatabase*(db: var SQLiteral, dbname: string, schema: string,
 cfg: DbConfig = defaultDbConfig, ignorableschemaerrors: openArray[string] = @["duplicate column name", "no such column"]) {.inline.} =
  ## Opens a database with a single schema and the given `DbConfig`.
  openDatabaseImpl(db, dbname, [schema], cfg, ignorableschemaerrors)


proc openDatabase*(db: var SQLiteral, dbname: string, schema: string, maxKbSize = 0, wal = true, exclusive = true) {.inline.} =
  ## Open database with a single schema.
  openDatabase(db, dbname, [schema], maxKbSize, wal, exclusive, @["duplicate column name", "no such column"])


proc optimize*(db: var SQLiteral, pagesize = -1, walautocheckpoint = -1) =
  ## Vacuums and optimizes the database.
  ##
  ## This proc should be run just before closing, when no other thread accesses the database.
  ##
  ## | In addition, database read/write performance ratio may be adjusted with parameters:
  ## | https://sqlite.org/pragma.html#pragma_page_size
  ## | https://www.sqlite.org/pragma.html#pragma_wal_checkpoint
  ensureOpen(db)
  if activeTransactions[db.index]:
    raise newException(ValueError, "Cannot optimize inside a transaction")
  if disabledTransactions[db.index]:
    raise newException(ValueError, "Cannot optimize while transactions are disabled")
  acquire(db.transactionlock)
  try:
    db.exes("PRAGMA optimize")
    if walautocheckpoint > -1: db.exes("PRAGMA wal_autocheckpoint = " & $walautocheckpoint)
    if pagesize > -1:
      db.exes("PRAGMA journal_mode = PERSIST")
      db.exes("PRAGMA page_size = " & $pagesize)
    db.exes("VACUUM")
    if pagesize > -1 and db.config.wal: db.exes("PRAGMA journal_mode = WAL")
    if walautocheckpoint > -1: db.config[].walAutocheckpoint = walautocheckpoint
  except:
    if db.loggerproc == nil:
      echo "Could not optimize ", db.dbname, ": ", getCurrentExceptionMsg()
  finally:
    release(db.transactionlock)


proc initBackup*(db: var SQLiteral, backupfilename: string):
 tuple[backupdb: Psqlite3, backuphandle: PSqlite3_Backup] =
  ## Initializes backup processing, returning variables to use with `stepBackup` proc.
  ##
  ## Note that `close` will fail with SQLITE_BUSY if there's an unfinished backup process going on.
  ensureOpen(db)
  db.checkRc(open(backupfilename, result.backupdb))
  db.transactionsDisabled:
    result.backuphandle = backup_init(result.backupdb, "main".cstring, db.sqlite, "main".cstring)
    if result.backuphandle == nil: db.checkRc(SQLITE_NULL)
    else: logMessage(db, "backup to " & backupfilename, 0)
    discard db.backupsinprogress.atomicInc


proc stepBackup*(db: var SQLiteral, backupdb: Psqlite3, backuphandle: PSqlite3_Backup, pagesperportion = 5.int32): int =
  ## Backs up a portion of the database pages (default: 5) to a destination initialized with `initBackup`.
  ##
  ## Returns percentage of progress; 100% means that backup has been finished.
  ##
  ## The idea `(check example 2)<https://sqlite.org/backup.html>`_ is to put the thread to sleep
  ## between portions so that other operations can proceed concurrently.
  ##
  ## **Example:**
  ##
  ## .. code-block:: Nim
  ##
  ##  from os import sleep
  ##  let (backupdb , backuphandle) = db.initBackup("./backup.db")
  ##  var progress: int
  ##  while progress < 100:
  ##    sleep(250)
  ##    progress = db.stepBackup(backupdb, backuphandle)
  ##
  ensureOpen(db)
  if unlikely(backupdb == nil or backuphandle == nil): db.checkRc(SQLITE_NULL)
  var rc = backup_step(backuphandle, pagesperportion)
  if rc == SQLITE_DONE:
    db.checkRc(backup_finish(backuphandle))
    db.checkRc(backupdb.close())
    discard db.backupsinprogress.atomicDec
    logMessage(db, "backup ok", 0)
    return 100
  if rc notin [SQLITE_OK, SQLITE_BUSY, SQLITE_LOCKED]:
    discard db.backupsinprogress.atomicDec
    logMessage(db, "backup failed", rc)
    discard backup_finish(backuphandle)
    discard backupdb.close()
    db.checkRc(rc)
  return 100 * (backuphandle.backup_pagecount - backuphandle.backup_remaining) div backuphandle.backup_pagecount


proc cancelBackup*(db: var SQLiteral, backupdb: Psqlite3, backuphandle: PSqlite3_Backup) =
  ## Cancels an ongoing backup process.
  ensureOpen(db)
  if unlikely(backupdb == nil or backuphandle == nil): db.checkRc(SQLITE_NULL)
  discard backup_finish(backuphandle)
  discard backupdb.close()
  discard db.backupsinprogress.atomicDec
  logMessage(db, "backup canceled", 0)


proc inMemory(db: SQLiteral): bool =
  db.dbname == ":memory:"


proc about*(db: SQLiteral, tolog = false) =
  ## outputs some info about the database.
  ## if tolog = false (default), echoes to stdout. If tolog = true and loggerproc is set, sends to logger procedure.
  ensureOpen(db)
  proc print(line: string) =
    if tolog and db.loggerproc != nil: logMessage(db, line, 0)
    else: echo line
  if not tolog: print ""
  print db.dbname & ": "
  print "SQLiteral=" & SQLiteralVersion
  print "SQLite=" & $libversion()
  print "Userversion=" & db.getTheString("PRAGMA user_version")
  print "Wal=" & $db.config.wal
  print "Exclusive=" & $db.config.exclusive
  let Get_options = db.prepareSql("PRAGMA compile_options")
  for row in db.rows(Get_options): print row.getString()
  discard finalize(Get_options)
  print "Pagesize=" & $db.getTheInt("PRAGMA page_size")
  print "WALautocheckpoint=" & $db.getTheInt("PRAGMA wal_autocheckpoint")
  if not db.inMemory:
    let fileKbsize = getFileSize(db.dbname) * 1024
    print "FileKbsize=" & $fileKbsize
    if db.config.maxKbsize > 0:
      print "MaxKbsize=" & $(db.config.maxKbsize)
      print "Sizeused=" & $(fileKbsize div ((db.config.maxKbsize).int)) & "%"
  if not tolog: print ""


when defined(staticSqlite):
  proc db_status(db: PSqlite3, op: int32, cur: ptr int32, highest: ptr int32, reset: int32): int32 {.cdecl, importc: "sqlite3_db_status".}
else:
  proc db_status(db: PSqlite3, op: int32, cur: ptr int32, highest: ptr int32, reset: int32): int32 {.cdecl, dynlib: Lib, importc: "sqlite3_db_status".}


proc getStatus*(db: SQLiteral, status: int, resethighest = false): (int, int) =
  ## Retrieves queried status info.
  ## See https://www.sqlite.org/c3ref/c_dbstatus_options.html
  ##
  ## **Example:**
  ##
  ## .. code-block:: Nim
  ##
  ##    const SQLITE_DBSTATUS_CACHE_USED = 1
  ##    echo "current cache usage: ", db.getStatus(SQLITE_DBSTATUS_CACHE_USED)[0]
  ensureOpen(db)
  var c, h: int32
  db.checkRc(db_status(db.sqlite, status.int32, addr c, addr h, resethighest.int32))
  return (c.int, h.int)


when defined(staticSqlite):
  proc callInterrupt(db: PSqlite3) {.cdecl, importc: "sqlite3_interrupt".}
else:
  proc callInterrupt(db: PSqlite3) {.cdecl, dynlib: Lib, importc: "sqlite3_interrupt".}

proc interrupt*(db: var SQLiteral) =
  ## Interrupts long running operations by calling https://www.sqlite.org/c3ref/interrupt.html
  ensureOpen(db)
  callInterrupt(db.sqlite)


proc finalizeOwnStatements(db: var SQLiteral) =
  if db.Transaction != nil:
    discard db.Transaction.finalize()
    db.Transaction = nil
  if db.Commit != nil:
    discard db.Commit.finalize()
    db.Commit = nil
  if db.Rollback != nil:
    discard db.Rollback.finalize()
    db.Rollback = nil
  finalizeRecords(takeDbStatements(db))

proc doCloseTemporary(db: var SQLiteral) =
  if db.backupsinprogress > 0:
    let msg = "Cannot reopen, backups still in progress: " & $db.backupsinprogress
    logMessage(db, msg, int(SQLITE_BUSY))
    raise SQLError(msg: msg, rescode: SQLITE_BUSY, dbname: db.dbname)
  if db.sqlite == nil:
    let msg = db.dbname & " database is not open"
    logMessage(db, msg, SqliteralErrorCode)
    raise SQLError(msg: msg, rescode: SqliteralErrorCode, dbname: db.dbname)
  finalizeOwnStatements(db)
  db.lifecycle = lcClosed
  let rc = close(db.sqlite)
  if rc != SQLITE_OK:
    let msg = db.dbname & " close failed: " & $rc
    logMessage(db, msg, int(rc))
    raise SQLError(msg: msg, rescode: rc, dbname: db.dbname)
  db.sqlite = nil

proc reopenConnection(db: var SQLiteral) =
  doCloseTemporary(db)
  var rc: int32
  if not db.config.readonly: rc = open(cstring(db.dbname), db.sqlite)
  else: rc = open_v2(cstring(db.dbname), db.sqlite, SQLITE_OPEN_READONLY, nil)

  if rc != SQLITE_OK:
    db.sqlite = nil
    db.lifecycle = lcClosed
    db.checkRc(rc)
  db.lifecycle = lcOpen
  nextDbToken(db)
  activateDbState(db)
  try:
    applyConnectionPragmas(db)
    db.Transaction = db.prepareSql("BEGIN IMMEDIATE".cstring)
    db.Commit = db.prepareSql("COMMIT".cstring)
    db.Rollback = db.prepareSql("ROLLBACK".cstring)
  except:
    try:
      finalizeOwnStatements(db)
      if db.sqlite != nil:
        let rc = close(db.sqlite)
        if rc != SQLITE_OK: discard close_v2(db.sqlite)
        db.sqlite = nil
    except:
      discard
    db.lifecycle = lcClosed
    raise

proc closeDatabase*(db: var SQLiteral) =
  ## Closes the database. Close is best-effort, idempotent and non-blocking.
  if db.lifecycle == lcClosed and db.sqlite == nil:
    return
  let idx = db.index
  if idx >= 0 and idx < MaxDatabases:
    if activeTransactions[idx]:
      raise newException(ValueError, "Cannot close database inside a transaction")
    if disabledTransactions[idx]:
      raise newException(ValueError, "Cannot close database while transactions are disabled")
  if not tryAcquire(db.transactionlock):
    logMessage(db, db.dbname & " close skipped: database busy", SQLITE_BUSY)
    return
  var logs: seq[(string, int)]
  try:
    if db.backupsinprogress > 0:
      logs.add (db.dbname & " closing with backups in progress: " & $db.backupsinprogress, int(SQLITE_BUSY))
    finalizeOwnStatements(db)
    if db.sqlite != nil:
      let rc = close(db.sqlite)
      if rc != SQLITE_OK:
        logs.add (db.dbname & " close failed: " & $rc & ", using close_v2", int(rc))
        let rc2 = close_v2(db.sqlite)
        if rc2 != SQLITE_OK:
          logs.add (db.dbname & " close_v2 failed: " & $rc2, int(rc2))
      db.sqlite = nil
  finally:
    db.lifecycle = lcClosed
    db.Transaction = nil
    db.Commit = nil
    db.Rollback = nil
    db.stmtToken = 0
    # Keep db.config: a closed database remembers its configuration so the
    # close/open pair is idempotent and applyConfig can inspect the requested
    # configuration even while closed.
    db.index = -1
    db.backupsinprogress = 0
    if idx >= 0 and idx < MaxDatabases:
      withLock(openlock):
        slotUsed[idx] = false
    release(db.transactionlock)
    deinitLock(db.transactionlock)
  for entry in logs:
    logMessage(db, entry[0], entry[1])
  logMessage(db, db.dbname & " closed", 0)

proc close*(db: var SQLiteral) {.deprecated.} = db.closeDatabase()

proc config*(db: SQLiteral): DbConfig =
  ## Returns a copy of the database connection configuration.
  if db.config == nil: return DbConfig()
  result = db.config[]
  result.loadedConfigPaths = @[]
  for path in db.config[].loadedConfigPaths:
    result.loadedConfigPaths.add path

proc applyConfig*(db: var SQLiteral, cfg: DbConfig) =
  ## Applies configuration changes to a database.
  ## | Raises SQLError if database was closed.
  ## | The configuration is not changed when applying fails.
  ##
  ## Runnable example:
  runnableExamples:
    import std/os, std/strutils
    let path = getTempDir() / "sqliteral_applycfg_example.db"
    var db: SQLiteral
    # Create a custom configuration and open the database with it.
    var cfg = DbConfig(wal: true, exclusive: true, foreignKeys: true)
    db.openDatabase(path, ["CREATE TABLE t(a INTEGER PRIMARY KEY)"], cfg)
    db.exes("INSERT INTO t VALUES (1)")
    # Closing keeps the configuration; the close/open pair is idempotent.
    db.closeDatabase()
    # Reopening without a config reuses the kept configuration.
    db.openDatabase(path, [])
    doAssert db.config.exclusive
    # Applying a new config with exclusive mode off reopens the connection
    # non-exclusively while keeping schema and data intact.
    cfg.exclusive = false
    db.applyConfig(cfg)
    doAssert db.getTheString("PRAGMA locking_mode").toLowerAscii == "normal"
    doAssert db.getTheInt("SELECT count(*) FROM t") == 1
    db.closeDatabase()
    removeFile(path)
    removeFile(path & "-wal")
    removeFile(path & "-shm")
  validateDbConfig(cfg)
  # ensureOpen(db)
  db.transactionsDisabled:
    let oldCfg = db.config[]
    let oldEff = oldCfg.exclusive and not oldCfg.readonly
    let newEff = cfg.exclusive and not cfg.readonly
    let needReopen = cfg.readonly != oldCfg.readonly or
      (oldEff and not newEff)
    db.config[] = cfg
    try:
      if needReopen:
        reopenConnection(db)
      else:
        applyConnectionPragmas(db)
    except:
      db.config[] = oldCfg
      raise

proc parseConfigBool(value, key, path: string): bool =
  case value.strip().toLowerAscii
  of "true", "on", "yes", "1": true
  of "false", "off", "no", "0": false
  else:
    raise newException(ValueError, "expected boolean")

proc parseConfigSync(value, key, path: string): SynchronousMode =
  case value.strip().toLowerAscii
  of "off": syncOff
  of "normal": syncNormal
  of "full": syncFull
  of "extra": syncExtra
  else:
    raise newException(ValueError, "expected one of default/off/normal/full/extra")

proc syncToString(mode: SynchronousMode): string =
  case mode
  of syncOff: "off"
  of syncNormal: "normal"
  of syncFull: "full"
  of syncExtra: "extra"

proc addDbConfig*(cfg: var DbConfig, path: string) =
  ## Overrides config with new params from file
  var c: Config
  try:
    c = loadConfig(path)
  except IOError as e:
    raise newException(ValueError, "cannot open config file '" & path & "': " & e.msg)
  except CatchableError as e:
    raise newException(ValueError, "config parse error in " & path & ": " & e.msg)
  for section in c.keys:
    if section.len > 0:
      raise newException(ValueError, "config sections are not supported in " & path)
  var next = cfg
  if c.hasKey(""):
    for key, value in c[""].pairs:
      let k = key.toLowerAscii
      try:
        case k
        of "wal": next.wal = parseConfigBool(value, k, path)
        of "exclusive": next.exclusive = parseConfigBool(value, k, path)
        of "foreignkeys": next.foreignKeys = parseConfigBool(value, k, path)
        of "synchronous": next.synchronous = parseConfigSync(value, k, path)
        of "maxkbsize": next.maxKbSize = parseInt(value.strip())
        of "walautocheckpoint": next.walAutocheckpoint = parseInt(value.strip())
        of "readonly": next.readonly = parseConfigBool(value, k, path)
        of "busytimeoutms": next.busyTimeoutMs = parseInt(value.strip())
        else:
          raise newException(ValueError, "unknown config key '" & key & "' in " & path)
      except ValueError as ve:
        if ve.msg.startsWith("unknown config key"): raise
        raise newException(ValueError, "bad value for '" & key & "' in " & path & ": " & ve.msg)
  try:
    validateDbConfig(next)
  except ValueError as ve:
    raise newException(ValueError, "invalid config in " & path & ": " & ve.msg)
  next.loadedConfigPaths.add path
  cfg = next

proc loadDbConfig*(paths: openArray[string]): DbConfig =
  ## Reads config files in order; later files win.
  result = DbConfig()
  for path in paths:
    addDbConfig(result, path)

proc loadDbConfig*(path: string): DbConfig =
  loadDbConfig([path])

proc saveDbConfig*(path: string, cfg: DbConfig) =
  ## Writes a config to file
  validateDbConfig(cfg)
  let text = "wal = " & $cfg.wal & "\n" &
    "exclusive = " & $cfg.exclusive & "\n" &
    "foreignKeys = " & $cfg.foreignKeys & "\n" &
    "synchronous = " & syncToString(cfg.synchronous) & "\n" &
    "maxKbSize = " & $cfg.maxKbSize & "\n" &
    "walAutocheckpoint = " & $cfg.walAutocheckpoint & "\n" &
    "readonly = " & $cfg.readonly & "\n" &
    "busyTimeoutMs = " & $cfg.busyTimeoutMs & "\n"
  try:
    writeFile(path, text)
  except CatchableError as e:
    raise newException(ValueError, "cannot write config file '" & path & "': " & e.msg)