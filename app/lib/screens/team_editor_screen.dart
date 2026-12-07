import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../demo_data.dart';
import '../match_engine.dart';

/// Add a team, or change one: its name, players, starting line-up and
/// officials. For testing, and for a team that isn't on the league system on
/// the day. Saved on the phone; nothing changes until Save is pressed.
class TeamEditorScreen extends StatefulWidget {
  const TeamEditorScreen({super.key, this.team});

  /// The team to change, or null to add a new one.
  final DemoTeam? team;

  @override
  State<TeamEditorScreen> createState() => _TeamEditorScreenState();
}

class _PlayerRow {
  final TextEditingController number;
  final TextEditingController name;
  String position;
  _PlayerRow({String number = '', String name = '', this.position = 'Player'})
      : number = TextEditingController(text: number),
        name = TextEditingController(text: name);

  int? get shirt => int.tryParse(number.text.trim());
  bool get isLibero => position == 'Libero';
}

class _OfficialRow {
  String role;
  final TextEditingController name;
  _OfficialRow({this.role = 'C', String name = ''})
      : name = TextEditingController(text: name);
}

class _TeamEditorScreenState extends State<TeamEditorScreen> {
  static const positions = [
    'Player',
    'Setter',
    'Outside Hitter',
    'Middle Blocker',
    'Opposite',
    'Libero',
  ];
  static const roles = {'C': 'Coach', 'AC': 'Assistant coach', 'T': 'Trainer', 'M': 'Medical'};
  static const _roman = ['I', 'II', 'III', 'IV', 'V', 'VI'];

  late final TextEditingController _name;
  final List<_PlayerRow> _players = [];
  final List<_OfficialRow> _officials = [];

  /// Shirt numbers of the starters in service order; null = not picked.
  final List<int?> _lineup = List.filled(6, null);
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    final team = widget.team;
    _name = TextEditingController(text: team?.name ?? '');
    if (team != null) {
      for (final p in team.sheet.roster) {
        _players.add(_PlayerRow(
          number: '${p.number}',
          name: p.name,
          position: p.position,
        ));
      }
      for (var i = 0; i < 6 && i < team.sheet.startingLineup.length; i++) {
        _lineup[i] = team.sheet.startingLineup[i];
      }
      for (final name in team.squad) {
        _players.add(_PlayerRow(name: name));
      }
      for (final o in team.officials) {
        _officials.add(_OfficialRow(role: o.role, name: o.name));
      }
    } else {
      for (var i = 0; i < 6; i++) {
        _players.add(_PlayerRow());
      }
    }
  }

  void _changed() {
    if (!_dirty) setState(() => _dirty = true);
  }

  List<int> get _starterChoices => [
        for (final p in _players)
          if (p.shirt != null && !p.isLibero) p.shirt!,
      ];

  /// Builds the team, or returns a message saying what to fix.
  (DemoTeam?, String?) _build(MatchEngine engine) {
    final name = _name.text.trim();
    if (name.isEmpty) return (null, 'Give the team a name.');

    // A player with a name but no number stays in the squad, off the sheet.
    final rows = [for (final p in _players) if (p.shirt != null) p];
    final squad = [
      for (final p in _players)
        if (p.shirt == null && p.name.text.trim().isNotEmpty) p.name.text.trim(),
    ];

    final numbers = {for (final p in rows) p.shirt!};
    final starters = [for (final n in _lineup) if (n != null && numbers.contains(n)) n];
    final liberos = {for (final p in rows) if (p.isLibero) p.shirt!};
    final playing = widget.team != null &&
        (widget.team!.id == engine.homeTeamId || widget.team!.id == engine.awayTeamId);
    // A team without six numbered players can be saved to finish later,
    // unless it is playing in this match.
    final unfinished = rows.length < 6 && !playing;
    if (!unfinished) {
      if (rows.length < 6) {
        return (null, 'A team playing this match needs at least 6 players with shirt numbers.');
      }
      if (starters.length != 6 || starters.toSet().length != 6) {
        return (null, 'Pick six different starters (I to VI).');
      }
      if (starters.any(liberos.contains)) {
        return (null, 'A libero can\'t be in the starting line-up.');
      }
    }

    final id = widget.team?.id ?? MatchEngine.uniqueTeamId(name, engine.teamLibrary);
    try {
      final team = DemoTeam.fromJson({
        'id': id,
        'name': name,
        'players': [
          for (final p in rows)
            {'number': p.shirt, 'name': p.name.text.trim(), 'position': p.position},
        ],
        'startingLineup': unfinished ? <int>[] : starters,
        'squad': squad,
        'officials': [
          for (final o in _officials)
            if (o.name.text.trim().isNotEmpty) {'role': o.role, 'name': o.name.text.trim()},
        ],
      }, strict: false);
      return (team, null);
    } on FormatException catch (e) {
      return (null, '${e.message}.');
    }
  }

  Future<void> _save(MatchEngine engine) async {
    final (team, problem) = _build(engine);
    final messenger = ScaffoldMessenger.of(context);
    if (team == null) {
      messenger.showSnackBar(SnackBar(content: Text(problem!)));
      return;
    }
    final ok = await engine.saveTeam(team, replacing: widget.team?.id);
    if (!mounted) return;
    if (!ok) {
      messenger.showSnackBar(const SnackBar(
          content: Text('This team is playing in a match that has started, so it is locked.')));
      return;
    }
    final notes = <String>[
      if (!team.ready) 'It needs 6 players with shirt numbers before it can play.',
      if (team.squad.isNotEmpty)
        '${team.squad.length} without a shirt number stay off the sheet.',
      if (team.sheet.roster.length > 14) 'The sheet has room for 14 players, so check who plays.',
    ];
    messenger.showSnackBar(SnackBar(
        content: Text(['Saved ${team.name}.', ...notes].join(' '))));
    _dirty = false;
    Navigator.of(context).pop(true);
  }

  Future<bool> _confirmDiscard() async {
    if (!_dirty) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: const Color(0xFF222222),
        title: const Text('Leave without saving?', style: TextStyle(color: Colors.white)),
        content: const Text('Your changes to this team will be lost.',
            style: TextStyle(color: Colors.white70)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Keep editing')),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Discard', style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    return ok == true;
  }

  InputDecoration _box(String label) => InputDecoration(
        labelText: label,
        isDense: true,
        border: const OutlineInputBorder(),
      );

  @override
  Widget build(BuildContext context) {
    final engine = context.watch<MatchEngine>();
    final choices = _starterChoices;
    final locked = widget.team != null && !engine.canEditTeam(widget.team!.id);

    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final navigator = Navigator.of(context);
        if (await _confirmDiscard()) {
          _dirty = false;
          navigator.pop();
        }
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF121212),
        appBar: AppBar(
          title: Text(widget.team == null ? 'Add a team' : 'Edit team',
              style: const TextStyle(fontWeight: FontWeight.bold)),
          backgroundColor: const Color(0xFF1E1E1E),
          actions: [
            if (!locked)
              TextButton.icon(
                key: const Key('save-team'),
                onPressed: () => _save(engine),
                icon: const Icon(Icons.check),
                label: const Text('Save'),
              ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            if (locked)
              Container(
                padding: const EdgeInsets.all(12),
                margin: const EdgeInsets.only(bottom: 12),
                color: Colors.orange[900],
                child: const Text(
                  'This team is playing and the match has started, so its sheet is '
                  'locked. Use a referee override for an illegal player.',
                  style: TextStyle(color: Colors.white),
                ),
              ),
            TextField(
              key: const Key('team-name'),
              controller: _name,
              enabled: !locked,
              decoration: _box('Team name'),
              onChanged: (_) => _changed(),
            ),
            const SizedBox(height: 16),
            const _Heading('Players'),
            const Text(
              'Shirt numbers must be different. The sheet has room for 14 players, '
              'including up to 2 liberos. A player with no number stays in the squad '
              'but is not on the sheet.',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
            const SizedBox(height: 8),
            for (var i = 0; i < _players.length; i++)
              Padding(
                key: ObjectKey(_players[i]),
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    SizedBox(
                      width: 64,
                      child: TextField(
                        key: Key('player-number-$i'),
                        controller: _players[i].number,
                        enabled: !locked,
                        keyboardType: TextInputType.number,
                        inputFormatters: [
                          FilteringTextInputFormatter.digitsOnly,
                          LengthLimitingTextInputFormatter(2),
                        ],
                        decoration: _box('No.'),
                        onChanged: (_) => setState(() => _dirty = true),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: Key('player-name-$i'),
                        controller: _players[i].name,
                        enabled: !locked,
                        textCapitalization: TextCapitalization.words,
                        decoration: _box('Name'),
                        onChanged: (_) => _changed(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 124,
                      child: DropdownButtonFormField<String>(
                        initialValue: _players[i].position,
                        isExpanded: true,
                        isDense: true,
                        decoration: _box('Position'),
                        items: [
                          for (final p in {...positions, _players[i].position})
                            DropdownMenuItem(value: p, child: Text(p, overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: locked
                            ? null
                            : (v) => setState(() {
                                  _players[i].position = v ?? 'Player';
                                  _dirty = true;
                                }),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Remove player',
                      icon: const Icon(Icons.close, color: Colors.white38),
                      onPressed: locked
                          ? null
                          : () => setState(() {
                                _players.removeAt(i);
                                _dirty = true;
                              }),
                    ),
                  ],
                ),
              ),
            if (!locked)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('add-player'),
                  onPressed: () => setState(() {
                    _players.add(_PlayerRow());
                    _dirty = true;
                  }),
                  icon: const Icon(Icons.person_add),
                  label: const Text('Add player'),
                ),
              ),
            const SizedBox(height: 16),
            const _Heading('Starting line-up (service order)'),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < 6; i++)
                  SizedBox(
                    key: Key('starter-$i'),
                    width: 96,
                    child: DropdownButtonFormField<int>(
                      // A new key when the choice or the players change, so
                      // the box shows the current pick.
                      key: ValueKey('${_lineup[i]}|${choices.join(',')}'),
                      initialValue: choices.contains(_lineup[i]) ? _lineup[i] : null,
                      isDense: true,
                      isExpanded: true,
                      decoration: _box(_roman[i]),
                      items: [
                        for (final n in choices) DropdownMenuItem(value: n, child: Text('#$n')),
                      ],
                      onChanged: locked
                          ? null
                          : (v) => setState(() {
                                _lineup[i] = v;
                                _dirty = true;
                              }),
                    ),
                  ),
              ],
            ),
            if (!locked)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  key: const Key('fill-lineup'),
                  onPressed: () => setState(() {
                    final first = choices.take(6).toList();
                    for (var i = 0; i < 6; i++) {
                      _lineup[i] = i < first.length ? first[i] : null;
                    }
                    _dirty = true;
                  }),
                  child: const Text('Use the first six players'),
                ),
              ),
            const SizedBox(height: 16),
            const _Heading('Team officials'),
            for (var i = 0; i < _officials.length; i++)
              Padding(
                key: ObjectKey(_officials[i]),
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    SizedBox(
                      width: 170,
                      child: DropdownButtonFormField<String>(
                        initialValue: roles.containsKey(_officials[i].role) ? _officials[i].role : 'C',
                        isDense: true,
                        isExpanded: true,
                        decoration: _box('Role'),
                        items: [
                          for (final r in roles.entries)
                            DropdownMenuItem(value: r.key, child: Text(r.value)),
                        ],
                        onChanged: locked
                            ? null
                            : (v) => setState(() {
                                  _officials[i].role = v ?? 'C';
                                  _dirty = true;
                                }),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _officials[i].name,
                        enabled: !locked,
                        textCapitalization: TextCapitalization.words,
                        decoration: _box('Name'),
                        onChanged: (_) => _changed(),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Remove official',
                      icon: const Icon(Icons.close, color: Colors.white38),
                      onPressed: locked
                          ? null
                          : () => setState(() {
                                _officials.removeAt(i);
                                _dirty = true;
                              }),
                    ),
                  ],
                ),
              ),
            if (!locked && _officials.length < 4)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => setState(() {
                    _officials.add(_OfficialRow());
                    _dirty = true;
                  }),
                  icon: const Icon(Icons.badge_outlined),
                  label: const Text('Add official'),
                ),
              ),
            const SizedBox(height: 32),
          ],
        ),
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(text,
            style: const TextStyle(
                color: Colors.lightBlueAccent, fontSize: 14, fontWeight: FontWeight.bold)),
      );
}
