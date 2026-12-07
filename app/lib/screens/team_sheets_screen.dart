import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../demo_data.dart';
import '../match_engine.dart';
import '../models.dart';
import 'team_editor_screen.dart';
import 'team_import_screen.dart';

/// The team sheets the app knows about: the two teams in this match first, then
/// the other teams. Teams come from assets/demo/demo_data.json until one is
/// added, imported or edited here; from then on they are saved on the phone.
class TeamSheetsScreen extends StatelessWidget {
  const TeamSheetsScreen({super.key});

  void _open(BuildContext context, Widget screen) =>
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen));

  Future<void> _chooseTeams(BuildContext context, MatchEngine engine) async {
    var home = engine.homeTeamId;
    var away = engine.awayTeamId;
    if (home == null || away == null) {
      // The built-in teams aren't in the library until something is saved.
      engine.ensureTeamLibrary();
      home = engine.homeTeamId;
      away = engine.awayTeamId;
    }
    if (!context.mounted) return;
    final picked = await showDialog<(String, String)>(
      context: context,
      builder: (c) => _ChooseTeamsDialog(
          teams: [for (final t in engine.teamLibrary) if (t.ready) t], home: home!, away: away!),
    );
    if (picked != null) await engine.chooseTeams(picked.$1, picked.$2);
  }

  Future<void> _delete(BuildContext context, MatchEngine engine, DemoTeam team) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: const Color(0xFF222222),
        title: Text('Delete ${team.name}?', style: const TextStyle(color: Colors.white)),
        content: const Text('It is removed from this phone.',
            style: TextStyle(color: Colors.white70)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Delete', style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    if (ok == true) await engine.deleteTeam(team.id);
  }

  Future<void> _forget(BuildContext context, MatchEngine engine) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: const Color(0xFF222222),
        title: const Text('Go back to the data file?', style: TextStyle(color: Colors.white)),
        content: const Text(
            'Every team added, imported or edited on this phone is removed, and the '
            'teams from demo_data.json are used again.',
            style: TextStyle(color: Colors.white70)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Remove them', style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    if (ok == true) await engine.forgetTeamChanges();
  }

  @override
  Widget build(BuildContext context) {
    final engine = context.watch<MatchEngine>();

    final others = [
      for (final t in engine.teamLibrary)
        if (t.id != engine.homeTeamId && t.id != engine.awayTeamId) t,
    ];

    DemoTeam? playing(Team side) =>
        engine.teamById(side == Team.home ? engine.homeTeamId : engine.awayTeamId);
    VoidCallback? editPlaying(Team side) {
      final team = playing(side);
      final id = side == Team.home ? engine.homeTeamId : engine.awayTeamId;
      if (!engine.canEditTeam(id)) return null;
      return () async {
        var t = team;
        if (t == null) {
          engine.ensureTeamLibrary();
          t = playing(side);
        }
        if (context.mounted && t != null) _open(context, TeamEditorScreen(team: t));
      };
    }

    return Scaffold(
      backgroundColor: const Color(0xFF121212),
      appBar: AppBar(
        title: const Text('Team sheets', style: TextStyle(fontWeight: FontWeight.bold)),
        backgroundColor: const Color(0xFF1E1E1E),
        elevation: 0,
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Row(
            children: [
              const Expanded(child: _SectionTitle('Playing this match')),
              if (engine.canChooseTeams)
                TextButton.icon(
                  key: const Key('choose-teams'),
                  onPressed: () => _chooseTeams(context, engine),
                  icon: const Icon(Icons.swap_horiz, size: 18),
                  label: const Text('Change teams'),
                ),
            ],
          ),
          _TeamCard(
            sheet: engine.homeTeamSheet,
            officials: engine.officials[Team.home] ?? const [],
            badge: 'HOME',
            badgeColor: Colors.blueAccent,
            startOpen: true,
            onEdit: editPlaying(Team.home),
          ),
          _TeamCard(
            sheet: engine.awayTeamSheet,
            officials: engine.officials[Team.away] ?? const [],
            badge: 'AWAY',
            badgeColor: Colors.redAccent,
            onEdit: editPlaying(Team.away),
          ),
          if (engine.matchStarted)
            const Padding(
              padding: EdgeInsets.fromLTRB(4, 6, 4, 0),
              child: Text(
                'The match has started, so these two sheets are locked.',
                style: TextStyle(color: Colors.white38, fontSize: 12),
              ),
            ),
          if (others.isNotEmpty) ...[
            const _SectionTitle('Other teams'),
            for (final t in others)
              _TeamCard(
                sheet: t.sheet,
                officials: t.officials,
                note: [
                  if (!t.ready) 'not ready: needs 6 numbered players',
                  if (t.squad.isNotEmpty) '${t.squad.length} without numbers',
                ].join(' · '),
                onEdit: () => _open(context, TeamEditorScreen(team: t)),
                onDelete: () => _delete(context, engine, t),
              ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const Key('add-team'),
                onPressed: () => _open(context, const TeamEditorScreen()),
                icon: const Icon(Icons.group_add),
                label: const Text('Add a team'),
              ),
              OutlinedButton.icon(
                key: const Key('import-teams'),
                onPressed: () => _open(context, const TeamImportScreen()),
                icon: const Icon(Icons.upload_file),
                label: const Text('Import from CSV'),
              ),
              if (engine.teamsEditedInApp && engine.canChooseTeams)
                TextButton(
                  key: const Key('forget-teams'),
                  onPressed: () => _forget(context, engine),
                  child: const Text('Go back to the data file',
                      style: TextStyle(color: Colors.redAccent)),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            engine.teamsEditedInApp
                ? 'These teams are saved on this phone (added, imported or edited here).'
                : 'These come from assets/demo/demo_data.json until you add, import '
                    'or edit a team here.',
            style: const TextStyle(color: Colors.white38, fontSize: 12),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

class _ChooseTeamsDialog extends StatefulWidget {
  const _ChooseTeamsDialog({required this.teams, required this.home, required this.away});
  final List<DemoTeam> teams;
  final String home;
  final String away;

  @override
  State<_ChooseTeamsDialog> createState() => _ChooseTeamsDialogState();
}

class _ChooseTeamsDialogState extends State<_ChooseTeamsDialog> {
  late String _home = widget.home;
  late String _away = widget.away;

  Widget _pick(String label, String value, ValueChanged<String> onChanged) =>
      DropdownButtonFormField<String>(
        initialValue: value,
        isExpanded: true,
        decoration: InputDecoration(labelText: label, border: const OutlineInputBorder()),
        items: [
          for (final t in widget.teams)
            DropdownMenuItem(value: t.id, child: Text(t.name, overflow: TextOverflow.ellipsis)),
        ],
        onChanged: (v) => setState(() => onChanged(v!)),
      );

  @override
  Widget build(BuildContext context) => AlertDialog(
        backgroundColor: const Color(0xFF222222),
        title: const Text('Who is playing?', style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _pick('Home', _home, (v) => _home = v),
            const SizedBox(height: 12),
            _pick('Away', _away, (v) => _away = v),
            if (_home == _away)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('Pick two different teams.',
                    style: TextStyle(color: Colors.orangeAccent)),
              ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(
            onPressed: _home == _away ? null : () => Navigator.pop(context, (_home, _away)),
            child: const Text('Use these'),
          ),
        ],
      );
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 12, 4, 8),
        child: Text(
          text,
          style: const TextStyle(
            color: Colors.lightBlueAccent,
            fontSize: 14,
            fontWeight: FontWeight.bold,
            letterSpacing: 0.5,
          ),
        ),
      );
}

class _TeamCard extends StatelessWidget {
  const _TeamCard({
    required this.sheet,
    required this.officials,
    this.badge,
    this.badgeColor = Colors.white54,
    this.startOpen = false,
    this.onEdit,
    this.onDelete,
    this.note = '',
  });

  final String note;

  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  final TeamSheet sheet;
  final List<Official> officials;
  final String? badge;
  final Color badgeColor;
  final bool startOpen;

  static const _roman = ['I', 'II', 'III', 'IV', 'V', 'VI'];

  @override
  Widget build(BuildContext context) {
    final lineup = [
      for (var i = 0; i < sheet.startingLineup.length && i < _roman.length; i++)
        '${_roman[i]} #${sheet.startingLineup[i]}',
    ].join('   ');

    return Card(
      color: const Color(0xFF1E1E1E),
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Theme(
        // Hide the divider lines Flutter draws around an expanded tile.
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          initiallyExpanded: startOpen,
          iconColor: Colors.white70,
          collapsedIconColor: Colors.white54,
          title: Row(
            children: [
              Flexible(
                child: Text(
                  sheet.teamName,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                ),
              ),
              if (badge != null) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    border: Border.all(color: badgeColor),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    badge!,
                    style: TextStyle(color: badgeColor, fontSize: 10, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ],
          ),
          subtitle: Text(
            '${sheet.roster.length} players${note.isEmpty ? '' : ' · $note'}',
            style: const TextStyle(color: Colors.white54, fontSize: 12),
          ),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Starting line-up (service order)',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
            const SizedBox(height: 2),
            Text(lineup, style: const TextStyle(color: Colors.white, fontSize: 13)),
            const SizedBox(height: 10),
            const Text('Players', style: TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 4),
            for (final p in sheet.roster)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    SizedBox(
                      width: 36,
                      child: Text(
                        '#${p.number}',
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                      ),
                    ),
                    Expanded(
                      child: Text(p.name, style: const TextStyle(color: Colors.white)),
                    ),
                    Text(
                      p.position,
                      style: TextStyle(
                        color: sheet.startingLineup.contains(p.number)
                            ? Colors.greenAccent
                            : Colors.white38,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            if (officials.isNotEmpty) ...[
              const SizedBox(height: 10),
              const Text('Officials', style: TextStyle(color: Colors.white54, fontSize: 12)),
              const SizedBox(height: 4),
              for (final o in officials)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(
                    '${o.role}: ${o.name}',
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                ),
            ],
            const SizedBox(height: 4),
            const Text(
              'Green = in the starting line-up',
              style: TextStyle(color: Colors.white24, fontSize: 11),
            ),
            if (onEdit != null || onDelete != null)
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (onDelete != null)
                    TextButton.icon(
                      onPressed: onDelete,
                      icon: const Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
                      label: const Text('Delete', style: TextStyle(color: Colors.redAccent)),
                    ),
                  if (onEdit != null)
                    TextButton.icon(
                      key: Key('edit-${sheet.teamName}'),
                      onPressed: onEdit,
                      icon: const Icon(Icons.edit, size: 18),
                      label: const Text('Edit'),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
