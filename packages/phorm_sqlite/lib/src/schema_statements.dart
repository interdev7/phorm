/// A table, column or index name, quoted in any of the ways SQLite accepts.
const sqlName = r'["`\[]?(\w+)["`\]]?';

final _token = RegExp(
  "'(?:[^']|'')*'" // text
  r'|"(?:[^"]|"")*"|`[^`]*`|\[[^\]]*\]' // quoted names
  r'|--[^\n]*|/\*[\s\S]*?(?:\*/|$)' // comments
  r'|\.?\w+|[\s\S]',
);

final _trigger = RegExp(
  r'^\s*CREATE\s+(?:TEMP\s+|TEMPORARY\s+)?TRIGGER\b',
  caseSensitive: false,
);

/// Splits [script] into statements at the semicolons that end one: not those
/// within quotes, comments or the body of a trigger. Comments are left out.
List<String> splitStatements(String script) {
  final statements = <String>[];
  final current = StringBuffer();
  // How many BEGIN and CASE of a trigger are still without their END.
  var depth = 0;

  void finish() {
    final statement = current.toString().trim();
    if (statement.isNotEmpty) statements.add(statement);
    current.clear();
    depth = 0;
  }

  for (final match in _token.allMatches(script)) {
    final token = match[0]!;
    if (token.startsWith('--') || token.startsWith('/*')) {
      current.write(' ');
      continue;
    }
    if (token == ';' && depth == 0) {
      finish();
      continue;
    }
    switch (token.toUpperCase()) {
      case 'BEGIN' || 'CASE' when _trigger.hasMatch(current.toString()):
        depth++;
      case 'END' when depth > 0:
        depth--;
    }
    current.write(token);
  }
  finish();
  return statements;
}

/// The name in a `CREATE TABLE [IF NOT EXISTS] <name>` [statement], or `null`
/// if it is not one.
String? createdTableName(String statement) => RegExp(
  r'^\s*CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?' + sqlName,
  caseSensitive: false,
).firstMatch(statement)?.group(1);

/// Whether [statement] is a `CREATE … IF NOT EXISTS`.
bool isIdempotent(String statement) => RegExp(
  r'^\s*CREATE\s[\w\s]*?\bIF\s+NOT\s+EXISTS\b',
  caseSensitive: false,
).hasMatch(statement);
