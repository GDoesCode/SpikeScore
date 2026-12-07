import 'demo_data.dart';
import 'match_engine.dart' show MatchEngine;

/// What [TeamCsv.read] found: the teams it could use, and a plain-English
/// line for everything it had to skip.
class TeamCsvResult {
  final List<DemoTeam> teams;
  final List<String> problems;
  const TeamCsvResult(this.teams, this.problems);
}

/// Reads team sheets from a CSV file (one row per player).
///
/// The column names are matched loosely, so the same reader takes the
/// SpikeScore template (csv-templates/players.csv) and most exports from a
/// league system. Recognised columns, in any order, any case:
///
/// * team: `team_id`, `team`, `team_name`, `club`, `squad` (if there is no
///   team column at all, every row is one team named [singleTeamName])
/// * shirt number: `shirt_number`, `shirt`, `number`, `no`, `jersey`
/// * name: `player_name`, `player`, `name`, `full_name`, or `first_name` with
///   `surname` / `last_name`
/// * position: `position`, `pos`
/// * libero: `is_libero`, `libero` (true / yes / y / 1 / x)
/// * starting position: `starting_position`, `start` (1 to 6, service order)
///
/// Commas, semicolons or tabs between values all work, and values may be in
/// double quotes.
class TeamCsv {
  static TeamCsvResult read(
    String text, {
    String singleTeamName = 'Imported team',
    Iterable<DemoTeam> existing = const [],
  }) {
    final rows = parse(text)
        .where((r) => r.any((cell) => cell.trim().isNotEmpty))
        .toList();
    if (rows.isEmpty) {
      return const TeamCsvResult([], ['The file is empty.']);
    }

    final header = [for (final h in rows.first) _key(h)];
    int col(List<String> names) {
      for (final n in names) {
        final i = header.indexOf(n);
        if (i >= 0) return i;
      }
      return -1;
    }

    final teamIdCol = col(['teamid', 'teamcode']);
    final teamNameCol = col(['teamname', 'team', 'club', 'clubteam', 'squad', 'teamtitle']);
    final numberCol = col(['shirtnumber', 'shirtno', 'shirt', 'number', 'no', 'num',
        'jersey', 'jerseynumber', 'playernumber']);
    final nameCol = col(['playername', 'player', 'name', 'fullname', 'playerfullname']);
    final firstCol = col(['firstname', 'forename', 'givenname', 'first']);
    final lastCol = col(['surname', 'lastname', 'familyname', 'last']);
    final positionCol = col(['position', 'pos', 'playerposition']);
    final liberoCol = col(['islibero', 'libero']);
    final startCol = col(['startingposition', 'start', 'startposition']);

    final problems = <String>[];
    if (numberCol < 0) {
      return const TeamCsvResult([], [
        'No shirt number column. The first row should name the columns, '
            'for example: team_id, shirt_number, player_name, position.',
      ]);
    }
    if (nameCol < 0 && firstCol < 0 && lastCol < 0) {
      problems.add('No player name column, so the players are numbers only.');
    }

    String cell(List<String> row, int i) => i >= 0 && i < row.length ? row[i].trim() : '';

    // Teams in the order they first appear.
    final order = <String>[];
    final names = <String, String>{};
    final players = <String, List<Map<String, dynamic>>>{};
    final starts = <String, Map<int, int>>{};

    for (var r = 1; r < rows.length; r++) {
      final row = rows[r];
      final line = r + 1;
      var key = cell(row, teamIdCol);
      var teamName = cell(row, teamNameCol);
      if (teamIdCol < 0 && teamNameCol < 0) teamName = singleTeamName;
      if (key.isEmpty) key = teamName;
      if (teamName.isEmpty) teamName = key;
      if (key.isEmpty) {
        problems.add('Row $line: no team, skipped.');
        continue;
      }

      final numberText = cell(row, numberCol).replaceAll('#', '');
      final number = int.tryParse(numberText);
      var name = cell(row, nameCol);
      if (name.isEmpty) {
        name = [cell(row, firstCol), cell(row, lastCol)].where((t) => t.isNotEmpty).join(' ');
      }
      if (number == null) {
        problems.add('Row $line: ${name.isEmpty ? 'a player' : name} has no shirt '
            'number, skipped (add them in the team editor).');
        continue;
      }

      var position = cell(row, positionCol);
      if (_yes(cell(row, liberoCol))) position = 'Libero';
      if (position.isEmpty) position = 'Player';

      if (!names.containsKey(key)) {
        order.add(key);
        names[key] = teamName;
        players[key] = [];
        starts[key] = {};
      }
      players[key]!.add({'number': number, 'name': name, 'position': position});
      final start = int.tryParse(cell(row, startCol));
      if (start != null && start >= 1 && start <= 6) starts[key]![start] = number;
    }

    final teams = <DemoTeam>[];
    final taken = [...existing];
    for (final key in order) {
      final name = names[key]!;
      // Re-importing the same team replaces it: keep the id it had.
      final id = teamIdCol >= 0
          ? key
          : (existing.where((t) => t.name.toLowerCase() == name.toLowerCase()).firstOrNull?.id ??
              MatchEngine.uniqueTeamId(name, taken));
      final s = starts[key]!;
      try {
        final team = DemoTeam.fromJson({
          'id': id,
          'name': name,
          'players': players[key],
          if (s.length == 6) 'startingLineup': [for (var p = 1; p <= 6; p++) s[p]],
        });
        teams.add(team);
        taken.add(team);
      } on FormatException catch (e) {
        problems.add('${e.message}, so it was not imported.');
      }
    }
    return TeamCsvResult(teams, problems);
  }

  static String _key(String header) =>
      header.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

  static bool _yes(String v) =>
      const ['true', 'yes', 'y', '1', 'x', 'l'].contains(v.trim().toLowerCase());

  /// Splits CSV text into rows of cells. Handles quoted values (with "" for
  /// a quote inside), Windows line endings, and comma, semicolon or tab
  /// separators (whichever the first line uses most).
  static List<List<String>> parse(String text) {
    if (text.startsWith('﻿')) text = text.substring(1);
    final firstLine = text.split('\n').first;
    var sep = ',';
    var best = ','.allMatches(firstLine).length;
    for (final c in [';', '\t']) {
      final n = c.allMatches(firstLine).length;
      if (n > best) {
        best = n;
        sep = c;
      }
    }

    final rows = <List<String>>[];
    var row = <String>[];
    final cellBuf = StringBuffer();
    var quoted = false;
    for (var i = 0; i < text.length; i++) {
      final c = text[i];
      if (quoted) {
        if (c == '"') {
          if (i + 1 < text.length && text[i + 1] == '"') {
            cellBuf.write('"');
            i++;
          } else {
            quoted = false;
          }
        } else {
          cellBuf.write(c);
        }
      } else if (c == '"') {
        quoted = true;
      } else if (c == sep) {
        row.add(cellBuf.toString());
        cellBuf.clear();
      } else if (c == '\n' || c == '\r') {
        if (c == '\r' && i + 1 < text.length && text[i + 1] == '\n') i++;
        row.add(cellBuf.toString());
        cellBuf.clear();
        rows.add(row);
        row = <String>[];
      } else {
        cellBuf.write(c);
      }
    }
    if (cellBuf.isNotEmpty || row.isNotEmpty) {
      row.add(cellBuf.toString());
      rows.add(row);
    }
    return rows;
  }
}
