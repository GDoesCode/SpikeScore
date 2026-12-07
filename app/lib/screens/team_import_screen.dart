import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../match_engine.dart';
import '../team_csv.dart';

/// Import team sheets from CSV text (one row per player), pasted in or typed.
/// Shows what it found before anything is saved.
class TeamImportScreen extends StatefulWidget {
  const TeamImportScreen({super.key});

  @override
  State<TeamImportScreen> createState() => _TeamImportScreenState();
}

class _TeamImportScreenState extends State<TeamImportScreen> {
  final _text = TextEditingController();
  final _teamName = TextEditingController();
  TeamCsvResult? _result;

  static const example = 'team_id,shirt_number,player_name,position,is_libero,starting_position\n'
      'rockets,1,A. Smith,Setter,false,1\n'
      'rockets,3,B. Jones,Outside Hitter,false,2\n'
      '...';

  void _check(MatchEngine engine) {
    setState(() {
      _result = TeamCsv.read(
        _text.text,
        singleTeamName: _teamName.text.trim().isEmpty ? 'Imported team' : _teamName.text.trim(),
        existing: engine.teamLibrary,
      );
    });
  }

  Future<void> _paste(MatchEngine engine) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (!mounted) return;
    if (text.trim().isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Nothing to paste: copy the CSV text first.')));
      return;
    }
    _text.text = text;
    _check(engine);
  }

  Future<void> _import(MatchEngine engine) async {
    final teams = _result?.teams ?? const [];
    if (teams.isEmpty) return;
    final n = await engine.importTeams(teams);
    if (!mounted) return;
    final skipped = teams.length - n;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Imported $n team${n == 1 ? '' : 's'}.'
          '${skipped > 0 ? ' $skipped left as they were: playing in a match that has started.' : ''}'),
    ));
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final engine = context.watch<MatchEngine>();
    final result = _result;
    final replacing = {for (final t in engine.teamLibrary) t.id};

    return Scaffold(
      backgroundColor: const Color(0xFF121212),
      appBar: AppBar(
        title: const Text('Import team sheets', style: TextStyle(fontWeight: FontWeight.bold)),
        backgroundColor: const Color(0xFF1E1E1E),
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          const Text(
            'Paste a CSV with one row per player. The first row names the columns: '
            'a team (team_id or team), shirt number and player name are needed; '
            'position, is_libero and starting_position (1 to 6) are optional. '
            'A team with the same id as one already here replaces it.\n\n'
            'VolleyZone roster: open the export in Excel, select all of the '
            'PlayersOfficials sheet, copy, and paste here. Players without a shirt '
            'number are kept off the sheet until you give them one.',
            style: TextStyle(color: Colors.white70, fontSize: 13),
          ),
          const SizedBox(height: 6),
          const SelectableText(example,
              style: TextStyle(color: Colors.white38, fontSize: 12, fontFamily: 'monospace')),
          const SizedBox(height: 12),
          Row(
            children: [
              FilledButton.tonalIcon(
                key: const Key('paste-csv'),
                onPressed: () => _paste(engine),
                icon: const Icon(Icons.content_paste),
                label: const Text('Paste'),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _teamName,
                  decoration: const InputDecoration(
                    labelText: 'Team name, if the file has no team column',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('csv-text'),
            controller: _text,
            minLines: 6,
            maxLines: 14,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            decoration: const InputDecoration(
              hintText: 'CSV text',
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() => _result = null),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              OutlinedButton(
                key: const Key('check-csv'),
                onPressed: () => _check(engine),
                child: const Text('Check'),
              ),
              const SizedBox(width: 12),
              if (result != null && result.teams.isNotEmpty)
                FilledButton(
                  key: const Key('import-csv'),
                  onPressed: () => _import(engine),
                  child: Text('Import ${result.teams.length} '
                      'team${result.teams.length == 1 ? '' : 's'}'),
                ),
            ],
          ),
          if (result != null) ...[
            const SizedBox(height: 16),
            for (final t in result.teams)
              ListTile(
                dense: true,
                leading: const Icon(Icons.groups, color: Colors.greenAccent),
                title: Text(t.name, style: const TextStyle(color: Colors.white)),
                subtitle: Text(
                  '${t.sheet.roster.length} players · starters '
                  '${t.sheet.startingLineup.map((n) => '#$n').join(' ')}'
                  '${replacing.contains(t.id) ? ' · replaces the team already here' : ''}',
                  style: const TextStyle(color: Colors.white54),
                ),
              ),
            for (final p in result.problems)
              ListTile(
                dense: true,
                leading: const Icon(Icons.warning_amber, color: Colors.orangeAccent),
                title: Text(p, style: const TextStyle(color: Colors.white70)),
              ),
          ],
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
