import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

import 'demo_data.dart';
import 'edition.dart';
import 'match_rules.dart';
import 'models.dart';
import 'scoresheet/scoresheet_format.dart';
import 'scoresheet/signature_slots.dart';

enum MatchMode { localLeague3Set, nationalLeague5Set }

enum Team {
  home,
  away;

  Team get other => this == Team.home ? Team.away : Team.home;
  String get label => this == Team.home ? 'Home' : 'Away';
}

/// [scoreAdjust] is a referee override: [MatchEvent.team]'s score in the
/// current set changes by [MatchEvent.delta] (for example to cancel points
/// won with an illegal player). It is not a rally: nobody rotates and the
/// serve stays where it is.
enum EventType { sides, firstServe, point, timeout, sub, newSet, scoreAdjust }

/// One thing that happened in the match. The event list is the single source
/// of truth: everything else (score, sets, subs, lineups, who is serving) is
/// derived from it.
class MatchEvent {
  final EventType type;
  final Team? team; // null for newSet
  final int? playerOff;
  final int? playerOn;

  /// When the event was recorded (the phone's local time). Null for events
  /// saved by older versions of the app. The scoresheet uses it for the match
  /// start and end times and the set durations.
  final DateTime? at;

  /// [EventType.scoreAdjust] only: points added (or taken away if negative).
  final int? delta;

  const MatchEvent(this.type,
      {this.team, this.playerOff, this.playerOn, this.at, this.delta});

  /// The same event, stamped with the time it was recorded.
  MatchEvent stamped(DateTime time) => MatchEvent(type,
      team: team,
      playerOff: playerOff,
      playerOn: playerOn,
      at: time,
      delta: delta);

  Map<String, dynamic> toJson() => {
        'type': type.name,
        if (team != null) 'team': team!.name,
        if (playerOff != null) 'off': playerOff,
        if (playerOn != null) 'on': playerOn,
        if (at != null) 'at': at!.millisecondsSinceEpoch,
        if (delta != null) 'delta': delta,
      };

  factory MatchEvent.fromJson(Map<String, dynamic> json) => MatchEvent(
        EventType.values.byName(json['type'] as String),
        team: json['team'] == null
            ? null
            : Team.values.byName(json['team'] as String),
        playerOff: json['off'] as int?,
        playerOn: json['on'] as int?,
        at: json['at'] is int
            ? DateTime.fromMillisecondsSinceEpoch(json['at'] as int)
            : null,
        delta: json['delta'] as int?,
      );
}

/// One service round (a team's run of serving), as written on the scoresheet.
///
/// A round starts when a team gains the serve and ends when the opponent wins
/// a rally (or the set ends). [startOwn] is the team's score when it gained
/// the serve, including the point that gave it the serve. [endOwn] is its
/// score when the round ended, so [pointsWon] counts only points won while
/// serving. The opponent can't score during a round, so [opponentScore] is
/// constant for its whole length.
class ServiceRound {
  static const romanNumerals = ['I', 'II', 'III', 'IV', 'V', 'VI'];

  final int setNumber;
  final Team team;

  /// Service-order slot 1 to 6 (I to VI): whose turn it is, counting from the
  /// first server of the set (I). The receiving team's first round is II.
  final int position;

  /// Jersey numbers who served in this round, in order. Normally one; more
  /// if the server was substituted mid-round.
  final List<int> servers;

  final int startOwn;
  final int endOwn;
  final int opponentScore;

  /// True while the round is in progress.
  final bool isOpen;

  /// Total points scored by both teams in the set at the moment this round
  /// ended (before the side-out point, if that is what ended it). Null while
  /// the round is open. The scoresheet uses it to tell which rounds ended
  /// before or after the change of sides in a deciding set.
  final int? closedAtTotal;

  const ServiceRound({
    required this.setNumber,
    required this.team,
    required this.position,
    required this.servers,
    required this.startOwn,
    required this.endOwn,
    required this.opponentScore,
    required this.isOpen,
    this.closedAtTotal,
  });

  int get pointsWon => endOwn - startOwn;
  String get positionLabel => romanNumerals[position - 1];
}

/// Mutable version used while replaying events.
class _Round {
  final int setNumber;
  final Team team;
  final int position;
  final List<int> servers;
  final int startOwn;
  final int opponentScore;
  int endOwn;
  bool open = true;
  int? closeTotal;

  void close(int totalPoints) {
    open = false;
    closeTotal = totalPoints;
  }

  _Round({
    required this.setNumber,
    required this.team,
    required this.position,
    required int server,
    required this.startOwn,
    required this.opponentScore,
  })  : servers = [server],
        endOwn = startOwn;

  ServiceRound toPublic() => ServiceRound(
        setNumber: setNumber,
        team: team,
        position: position,
        servers: List.unmodifiable(servers),
        startOwn: startOwn,
        endOwn: endOwn,
        opponentScore: opponentScore,
        isOpen: open,
        closedAtTotal: closeTotal,
      );
}

/// One team's numbers for the current set, computed by replaying events.
class _TeamState {
  int score = 0;
  int setsWon = 0;
  int timeOuts = 0;
  int subCount = 0;

  /// How many times this team has rotated this set. Decides whose turn it is
  /// in the service order (see [serviceSlot]).
  int rotations = 0;

  /// Jersey numbers in court-position order: index 0 is position I (the
  /// server), then II, III, IV, V, VI.
  List<int> onCourt;

  /// player -> the player they swapped with (stored in both directions).
  final Map<int, int> subPairs = {};

  /// player -> how many swaps that starter/sub pair has made (shared by both).
  final Map<int, int> pairSubCounts = {};

  _TeamState(List<int> lineup) : onCourt = List.of(lineup);

  void startSet(List<int> lineup) {
    score = 0;
    timeOuts = 0;
    subCount = 0;
    subPairs.clear();
    pairSubCounts.clear();
    rotations = 0;
    onCourt = List.of(lineup);
  }

  /// Clockwise rotation: position II moves to I, I moves to VI.
  void rotate() {
    onCourt.add(onCourt.removeAt(0));
    rotations++;
  }

  /// 0 to 5: which starter's turn it is in the service order. After k
  /// rotations the server is the starter who began in position k + 1.
  int get serviceSlot => rotations % 6;
}

class _Derived {
  int currentSet = 1;

  /// null until the first serve of the set has been chosen.
  Team? servingTeam;

  /// The team on the left of the scoreboard right now. Defaults to home until
  /// the scorer chooses.
  Team leftTeam = Team.home;

  /// False at the start of the first set and the deciding set (the coin
  /// tosses) until the scorer chooses which team is on the left.
  bool sidesChosen = false;

  /// Deciding set only: true once the teams have changed ends at 8 points.
  bool changeDone = false;

  /// Set number -> the team that was on the left when the set started.
  final Map<int, Team> startLeft = {};

  /// Set number -> the team that served first in that set.
  final Map<int, Team> firstServers = {};

  final Map<Team, _TeamState> teams;
  final List<String> setHistory = [];

  /// Every service round of the match, in order, across all sets.
  final List<_Round> rounds = [];

  /// The round in progress, or null between rounds (e.g. set over).
  _Round? openRound;

  _Derived(this.teams);
}

class MatchEngine extends ChangeNotifier {
  static const _storageKey = 'spikescore_match_v4';

  /// Where the format and rules (the Settings screen) are kept. Separate from
  /// the match so they survive a reset or a change of teams.
  static const String _settingsKey = 'spikescore_settings_v1';

  /// Where teams added, imported or edited in the app are kept (see
  /// [saveTeam]). While it is there it is used instead of the teams in
  /// assets/demo/demo_data.json.
  static const String _savedTeamsKey = 'spikescore_teams_v1';

  SharedPreferences? _prefs;
  MatchMode _matchMode = MatchMode.localLeague3Set;
  ScoresheetFormat _sheetFormat = ScoresheetFormat.bva;
  MatchRules _rules = const MatchRules();
  final List<MatchEvent> _events = [];
  late _Derived _s;

  /// Drawn signatures by slot id (see SignatureSlots). Each is a list of
  /// strokes; each stroke a list of [x, y] points where x and y run 0 to 1
  /// across a pad whose width is [signaturePadAspect] times its height.
  final Map<String, List<List<List<double>>>> _signatures = {};

  /// Width / height of the signature pad. Strokes are stored relative to it.
  static const double signaturePadAspect = 4.0;

  String _notes = '';

  /// Set by a referee override when the match goes ahead without the
  /// pre-match signatures (for example a captain who hasn't arrived yet).
  bool _preMatchWaived = false;

  /// Most valuable player of each team (jersey number), chosen at the end of
  /// the match by the opposing captain, as the sheet says ("For Team A,
  /// nominated by team B").
  final Map<Team, int> _mvp = {};

  /// Referee overrides, oldest first (see [overrides]).
  final List<RefereeOverride> _overrides = [];

  late TeamSheet homeTeamSheet;
  late TeamSheet awayTeamSheet;

  /// Where the editable teams / match details file lives in the app.
  static const String demoDataAsset = 'assets/demo/demo_data.json';

  /// Competition, venue, date and so on for the sheet header (from the demo
  /// data file; blank if there isn't one).
  MatchInfo matchInfo = const MatchInfo();

  /// Coaches and other team officials for the sheet (from the demo data file).
  Map<Team, List<Official>> officials = {Team.home: [], Team.away: []};

  /// Every team the app knows: from the demo data file, or the teams saved
  /// on the phone once one is added, imported or edited (empty if neither
  /// exists yet), for the Team sheets screen.
  List<DemoTeam> teamLibrary = const [];

  /// Which team in [teamLibrary] is playing at home / away (null while the
  /// built-in teams are in use).
  String? homeTeamId;
  String? awayTeamId;

  /// True when the teams come from the phone (added, imported or edited in
  /// the app) rather than from the demo data file.
  bool teamsEditedInApp = false;

  /// Set when the demo data file exists but couldn't be used. The screen shows
  /// it so a typo in the file isn't silently ignored.
  String? demoDataError;

  /// Where event times come from. Tests replace it with a fake clock.
  final DateTime Function() _clock;

  /// True in SpikeScore Lite (see [Edition]): teams are Home and Away with
  /// shirt numbers only, nothing is signed and nothing locks.
  final bool isLite;

  /// Pass [prefs] to load synchronously (tests, or if you await
  /// SharedPreferences.getInstance() in main). Without it the engine loads
  /// in the background and is usable immediately. [homeTeam] and [awayTeam]
  /// replace the built-in teams (used by tests). [clock] stamps each recorded
  /// event (default: the phone's clock).
  MatchEngine({
    SharedPreferences? prefs,
    TeamSheet? homeTeam,
    TeamSheet? awayTeam,
    DateTime Function()? clock,
    bool? lite,
  })  : _clock = clock ?? DateTime.now,
        isLite = lite ?? Edition.lite {
    _prefs = prefs;
    if (isLite) {
      _initLiteTeams();
    } else {
      _initDefaultTeams();
    }
    if (homeTeam != null) homeTeamSheet = homeTeam;
    if (awayTeam != null) awayTeamSheet = awayTeam;
    _s = _replay();
    if (prefs != null) {
      _restoreSettings(prefs);
      if (!isLite && homeTeam == null && awayTeam == null) _restoreTeams(prefs);
      _s = _replay();
      _restore(prefs);
    } else {
      _loadAsync();
    }
  }

  // ---------------------------------------------------------------------------
  // Setup & persistence
  // ---------------------------------------------------------------------------

  void _initDefaultTeams() {
    // The order of startingLineup is the court order: position I (server)
    // first, then II, III, IV, V, VI.
    homeTeamSheet = TeamSheet(
      teamName: "Home Team",
      roster: [
        Player(number: 1, name: "A. Smith", position: "Setter"),
        Player(number: 3, name: "B. Jones", position: "Outside Hitter"),
        Player(number: 5, name: "C. Davies", position: "Middle Blocker"),
        Player(number: 7, name: "D. Evans", position: "Opposite"),
        Player(number: 9, name: "E. Taylor", position: "Outside Hitter"),
        Player(number: 11, name: "F. Thomas", position: "Middle Blocker"),
        Player(number: 13, name: "G. Roberts", position: "Setter"),
        Player(number: 15, name: "H. Walker", position: "Outside Hitter"),
      ],
      startingLineup: [1, 3, 5, 7, 9, 11],
    );

    awayTeamSheet = TeamSheet(
      teamName: "Away Team",
      roster: [
        Player(number: 2, name: "J. Wilson", position: "Setter"),
        Player(number: 4, name: "K. Wright", position: "Outside Hitter"),
        Player(number: 6, name: "L. Thompson", position: "Middle Blocker"),
        Player(number: 8, name: "M. White", position: "Opposite"),
        Player(number: 10, name: "N. Hughes", position: "Outside Hitter"),
        Player(number: 12, name: "O. Edwards", position: "Middle Blocker"),
        Player(number: 14, name: "P. Green", position: "Setter"),
        Player(number: 16, name: "Q. Hall", position: "Outside Hitter"),
      ],
      startingLineup: [2, 4, 6, 8, 10, 12],
    );
  }

  /// Lite: no names, just shirt numbers 1 to 14, and 1 to 6 start.
  void _initLiteTeams() {
    TeamSheet team(String name) => TeamSheet(
          teamName: name,
          roster: [for (var n = 1; n <= 14; n++) Player(number: n, name: '')],
          startingLineup: const [1, 2, 3, 4, 5, 6],
        );
    homeTeamSheet = team('Home');
    awayTeamSheet = team('Away');
  }

  TeamSheet sheetOf(Team team) =>
      team == Team.home ? homeTeamSheet : awayTeamSheet;

  /// Replace the team sheets. Only allowed before the match starts.
  /// (Team sheets are not saved yet: after a restart the defaults are used.)
  void setTeams(TeamSheet home, TeamSheet away) {
    if (matchStarted) return;
    homeTeamSheet = home;
    awayTeamSheet = away;
    _s = _replay();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Teams added, imported or edited in the app
  // ---------------------------------------------------------------------------

  /// True if [teamId]'s sheet can be changed now. The two teams playing are
  /// locked once the match has started (the captains confirm their sheets);
  /// any other team can be changed at any time. Lite has no team sheets.
  bool canEditTeam(String? teamId) =>
      !isLite &&
      (!matchStarted || (teamId != homeTeamId && teamId != awayTeamId));

  /// True if the teams playing can be swapped for others now.
  bool get canChooseTeams => !isLite && !matchStarted;

  DemoTeam? teamById(String? id) {
    for (final t in teamLibrary) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// Makes sure the two teams on the sheet are in [teamLibrary], so they can
  /// be edited even when the built-in teams are in use.
  void ensureTeamLibrary() {
    if (isLite) return;
    if (homeTeamId != null && awayTeamId != null) return;
    final lib = [...teamLibrary];
    String add(TeamSheet sheet, Team side) {
      final team = DemoTeam(uniqueTeamId(sheet.teamName, lib), sheet, officials[side] ?? const []);
      lib.add(team);
      return team.id;
    }
    homeTeamId ??= add(homeTeamSheet, Team.home);
    awayTeamId ??= add(awayTeamSheet, Team.away);
    teamLibrary = lib;
  }

  /// A short id made from [name] that no team in [library] uses yet.
  static String uniqueTeamId(String name, Iterable<DemoTeam> library) {
    var base = name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');
    base = base.replaceAll(RegExp(r'^-+|-+$'), '');
    if (base.isEmpty) base = 'team';
    final used = {for (final t in library) t.id};
    var id = base;
    for (var n = 2; used.contains(id); n++) {
      id = '$base-$n';
    }
    return id;
  }

  /// Adds [team], or replaces the team with id [replacing] (or the same id).
  /// If it is one of the teams playing, the sheet changes straight away.
  /// Returns false (and changes nothing) if the team is locked.
  Future<bool> saveTeam(DemoTeam team, {String? replacing}) async {
    ensureTeamLibrary();
    final oldId = replacing ?? team.id;
    if (teamById(oldId) != null && !canEditTeam(oldId)) return false;
    if (team.id != oldId && teamById(team.id) != null) return false;
    if (!team.ready && (oldId == homeTeamId || oldId == awayTeamId)) return false;
    final lib = [...teamLibrary];
    final i = lib.indexWhere((t) => t.id == oldId);
    if (i >= 0) {
      lib[i] = team;
    } else {
      lib.add(team);
    }
    teamLibrary = lib;
    if (homeTeamId == oldId) homeTeamId = team.id;
    if (awayTeamId == oldId) awayTeamId = team.id;
    await _teamsChanged();
    return true;
  }

  /// Adds the [teams] read from a file, replacing any team with the same id.
  /// A team that is playing in a match already started is left as it is, and
  /// so is a playing team whose new sheet isn't [DemoTeam.ready].
  /// Returns the number of teams added or replaced.
  Future<int> importTeams(List<DemoTeam> teams) async {
    ensureTeamLibrary();
    final lib = [...teamLibrary];
    var count = 0;
    for (final team in teams) {
      final i = lib.indexWhere((t) => t.id == team.id);
      if (i >= 0 && !canEditTeam(team.id)) continue;
      final playing = team.id == homeTeamId || team.id == awayTeamId;
      if (playing && !team.ready) continue;
      if (i >= 0) {
        lib[i] = team;
      } else {
        lib.add(team);
      }
      count++;
    }
    teamLibrary = lib;
    if (count > 0) await _teamsChanged();
    return count;
  }

  /// Removes a team that isn't playing in this match.
  Future<bool> deleteTeam(String id) async {
    if (id == homeTeamId || id == awayTeamId || teamById(id) == null) return false;
    teamLibrary = [for (final t in teamLibrary) if (t.id != id) t];
    await _teamsChanged();
    return true;
  }

  /// Picks the two teams playing. Only before the match starts.
  Future<bool> chooseTeams(String homeId, String awayId) async {
    if (!canChooseTeams || homeId == awayId) return false;
    if (teamById(homeId)?.ready != true || teamById(awayId)?.ready != true) return false;
    homeTeamId = homeId;
    awayTeamId = awayId;
    await _teamsChanged();
    return true;
  }

  /// Forgets every team added, imported or edited in the app and goes back
  /// to the demo data file (or the built-in teams). Only before the match.
  Future<bool> forgetTeamChanges() async {
    if (!canChooseTeams) return false;
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    await prefs.remove(_savedTeamsKey);
    teamsEditedInApp = false;
    teamLibrary = const [];
    homeTeamId = awayTeamId = null;
    officials = {Team.home: [], Team.away: []};
    matchInfo = const MatchInfo();
    _initDefaultTeams();
    await _loadDemoData();
    _s = _replay();
    notifyListeners();
    await _save();
    return true;
  }

  /// Puts the chosen teams on the sheet, then saves the library.
  Future<void> _teamsChanged() async {
    teamsEditedInApp = true;
    final home = teamById(homeTeamId);
    final away = teamById(awayTeamId);
    if (home != null && away != null && !matchStarted) {
      homeTeamSheet = home.sheet;
      awayTeamSheet = away.sheet;
      officials = {Team.home: home.officials, Team.away: away.officials};
      _s = _replay();
    }
    notifyListeners();
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    await prefs.setString(
      _savedTeamsKey,
      jsonEncode({
        'home': homeTeamId,
        'away': awayTeamId,
        'teams': [for (final t in teamLibrary) t.toJson()],
      }),
    );
    await _save();
  }

  /// Reads the teams saved on the phone, if any. They replace the demo data
  /// file's teams (the match details from the file stay).
  void _restoreTeams(SharedPreferences prefs) {
    final raw = prefs.getString(_savedTeamsKey);
    if (raw == null) return;
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final teams = [
        for (final t in data['teams'] as List)
          DemoTeam.fromJson(t as Map<String, dynamic>, strict: false),
      ];
      DemoTeam? find(Object? id) {
        for (final t in teams) {
          if (t.id == id) return t;
        }
        return null;
      }

      final home = find(data['home']);
      final away = find(data['away']);
      if (home == null || away == null || identical(home, away)) return;
      if (!home.ready || !away.ready) return;
      teamLibrary = teams;
      homeTeamId = home.id;
      awayTeamId = away.id;
      homeTeamSheet = home.sheet;
      awayTeamSheet = away.sheet;
      officials = {Team.home: home.officials, Team.away: away.officials};
      teamsEditedInApp = true;
    } catch (e) {
      debugPrint('SpikeScore: could not read the saved teams: $e');
    }
  }

  Future<void> _loadAsync() async {
    final prefs = await SharedPreferences.getInstance();
    _prefs = prefs;
    if (_events.isEmpty) {
      _restoreSettings(prefs);
      _s = _replay();
    }
    // The teams must be in place before the saved match is replayed on them.
    // Lite has no team data, so it never reads the demo file.
    if (!isLite) {
      await _loadDemoData();
      if (_events.isEmpty) {
        _restoreTeams(prefs);
        _s = _replay();
      }
    }
    // If the scorer already tapped before loading finished, keep what they
    // did rather than overwriting it with older saved data.
    if (_events.isEmpty) {
      _restore(prefs);
    }
    notifyListeners();
  }

  /// Reads assets/demo/demo_data.json: teams, players, officials and the
  /// match details. No file means the built-in teams are used.
  Future<void> _loadDemoData() async {
    final String source;
    try {
      source = await rootBundle.loadString(demoDataAsset);
    } on FlutterError {
      debugPrint('SpikeScore: no $demoDataAsset, using the built-in teams');
      return;
    }

    try {
      final data = DemoData.parse(source);
      if (_events.isNotEmpty) return; // never swap teams in the middle of a match
      homeTeamSheet = data.home.sheet;
      awayTeamSheet = data.away.sheet;
      matchInfo = data.info;
      teamLibrary = data.teams;
      homeTeamId = data.home.id;
      awayTeamId = data.away.id;
      officials = {Team.home: data.home.officials, Team.away: data.away.officials};
      _s = _replay();
      demoDataError = null;
    } catch (e) {
      demoDataError = '$e';
      debugPrint('SpikeScore: could not use $demoDataAsset: $e');
    }
  }

  /// A fingerprint of the two teams. A saved match only makes sense on the
  /// teams it was played with, so it is thrown away if this changes.
  String _teamsKey() {
    Map<String, dynamic> one(TeamSheet t) => {
          'n': t.teamName,
          'l': t.startingLineup,
          'r': [for (final p in t.roster) [p.number, p.name, p.position]],
        };
    return jsonEncode({'h': one(homeTeamSheet), 'a': one(awayTeamSheet)});
  }

  void _restore(SharedPreferences prefs) {
    final raw = prefs.getString(_storageKey);
    if (raw == null) return;

    try {
      final saved = (jsonDecode(raw) as Map<String, dynamic>)['teams'];
      if (saved is String && saved != _teamsKey()) {
        debugPrint('SpikeScore: the teams changed, so the saved match was dropped.');
        return;
      }
    } catch (_) {
      // Unreadable data is handled just below.
    }

    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      _matchMode = MatchMode.values.byName(data['mode'] as String);
      final savedRules = data['rules'];
      if (savedRules is Map<String, dynamic>) {
        _rules = MatchRules.fromJson(savedRules);
      }
      final events = (data['events'] as List)
          .map((e) => MatchEvent.fromJson(e as Map<String, dynamic>))
          .toList();
      _events
        ..clear()
        ..addAll(events);
      _s = _replay();
    } catch (e) {
      debugPrint('SpikeScore: could not restore saved match: $e');
      _events.clear();
      _s = _replay();
    }

    _signatures.clear();
    _notes = '';
    _preMatchWaived = false;
    _mvp.clear();
    _overrides.clear();
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final savedNotes = data['notes'];
      if (savedNotes is String) _notes = savedNotes;
      _preMatchWaived = data['preMatchWaived'] == true;
      final overrides = data['overrides'];
      if (overrides is List) {
        _overrides.addAll(overrides
            .map((o) => RefereeOverride.fromJson(o as Map<String, dynamic>)));
      }
      final mvp = data['mvp'];
      if (mvp is Map<String, dynamic>) {
        mvp.forEach((t, n) => _mvp[Team.values.byName(t)] = n as int);
      }
      final saved = data['signatures'];
      if (saved is Map<String, dynamic>) {
        saved.forEach((id, strokes) {
          _signatures[id] = (strokes as List)
              .map((stroke) => (stroke as List)
                  .map((p) => (p as List).map((n) => (n as num).toDouble()).toList())
                  .toList())
              .toList();
        });
      }
    } catch (e) {
      debugPrint('SpikeScore: could not restore signatures: $e');
      _signatures.clear();
    }
  }

  Future<void> _save() async {
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    await prefs.setString(
      _storageKey,
      jsonEncode({
        'mode': _matchMode.name,
        'rules': _rules.toJson(),
        'teams': _teamsKey(),
        'events': _events.map((e) => e.toJson()).toList(),
        'signatures': _signatures,
        'notes': _notes,
        'preMatchWaived': _preMatchWaived,
        'mvp': {for (final e in _mvp.entries) e.key.name: e.value},
        'overrides': [for (final o in _overrides) o.toJson()],
      }),
    );
  }

  /// Adds an event, updates the screen immediately, then saves in the
  /// background. State is already updated by the time the returned future
  /// completes its first step, so callers don't need to await it to read the
  /// new score.
  Future<void> _record(MatchEvent event) async {
    final closedBefore = _closedRoundCount();
    _events.add(event.at == null ? event.stamped(_clock()) : event);
    _s = _replay();
    _logClosedRounds(closedBefore);
    notifyListeners();
    await _save();
  }

  // Rounds always close in order, so the closed ones are a prefix of the list.
  int _closedRoundCount() => _s.rounds.where((r) => !r.open).length;

  /// Debug only: prints one line for every service round that finished since
  /// [alreadyLogged] rounds were closed, laid out like the scoresheet row:
  /// set, team, service-order position (I to VI), the number of the starter
  /// in that position, then the team's score when the round ended, e.g.
  /// "[service] Set 1 Home I #1: 3". If someone else served the round (a
  /// substitute), they are added: "[service] Set 1 Home I #1 (served: #13): 3".
  /// Only runs for newly recorded events, never during replay, undo or restore.
  void _logClosedRounds(int alreadyLogged) {
    if (!kDebugMode) return;
    final closed = _s.rounds.where((r) => !r.open).toList();
    for (var i = alreadyLogged; i < closed.length; i++) {
      final r = closed[i];
      final starter = sheetOf(r.team).startingLineup[r.position - 1];
      final position = ServiceRound.romanNumerals[r.position - 1];
      final servers = r.servers.map((n) => '#$n').join(', ');
      final servedBy =
          (r.servers.length == 1 && r.servers.first == starter) ? '' : ' (served: $servers)';
      debugPrint(
        '[service] Set ${r.setNumber} ${r.team.label} $position #$starter$servedBy: ${r.endOwn}',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Replay: events -> state
  // ---------------------------------------------------------------------------

  _Derived _replay() {
    final s = _Derived({
      Team.home: _TeamState(homeTeamSheet.startingLineup),
      Team.away: _TeamState(awayTeamSheet.startingLineup),
    });

    for (final e in _events) {
      final team = e.team;

      switch (e.type) {
        case EventType.sides:
          {
            if (team == null) break;
            s.leftTeam = team;
            s.sidesChosen = true;
            s.startLeft[s.currentSet] = team;
            break;
          }

        case EventType.firstServe:
          {
            s.servingTeam = team;
            if (team != null) {
              s.firstServers[s.currentSet] = team;
              _openRound(s, team);
            }
            break;
          }

        case EventType.point:
          {
            // Defensive: ignore points before the serve is chosen or after
            // the set has ended.
            if (team == null || s.servingTeam == null || _isComplete(s)) break;
            final t = s.teams[team]!;
            final totalBefore =
                s.teams[Team.home]!.score + s.teams[Team.away]!.score;
            t.score++;
            if (team == s.servingTeam) {
              // The serving team keeps serving; its current round grows.
              s.openRound?.endOwn = t.score;
            } else {
              // Side-out: the receiving team wins the rally, gains the serve
              // and rotates. The previous round ended just before this point.
              s.openRound?.close(totalBefore);
              s.servingTeam = team;
              t.rotate();
              _openRound(s, team);
            }
            if (s.currentSet == _maxSets &&
                !s.changeDone &&
                (s.teams[Team.home]!.score >= _rules.changeEndsAt ||
                    s.teams[Team.away]!.score >= _rules.changeEndsAt)) {
              // Deciding set: the teams change ends when a team reaches 8.
              s.changeDone = true;
              s.leftTeam = s.leftTeam.other;
            }
            if (_isComplete(s)) {
              // The set is over: the last round ends at the final score.
              s.openRound?.close(totalBefore + 1);
              s.openRound = null;
            }
            break;
          }

        case EventType.timeout:
          {
            if (team == null) break;
            s.teams[team]!.timeOuts++;
            break;
          }

        case EventType.sub:
          {
            if (team == null) break;
            final t = s.teams[team]!;
            final off = e.playerOff!;
            final on = e.playerOn!;

            // If the server is replaced mid-round, the substitute serves on.
            final replacesServer = s.servingTeam == team &&
                t.onCourt.isNotEmpty &&
                t.onCourt[0] == off;

            // The replacement takes the court position of the player leaving.
            final index = t.onCourt.indexOf(off);
            if (index != -1) t.onCourt[index] = on;
            if (replacesServer) s.openRound?.servers.add(on);

            t.subPairs[off] = on;
            t.subPairs[on] = off;

            final swaps = (t.pairSubCounts[off] ?? 0) + 1;
            t.pairSubCounts[off] = swaps;
            t.pairSubCounts[on] = swaps;

            t.subCount++;
            break;
          }

        case EventType.scoreAdjust:
          {
            if (team == null || e.delta == null) break;
            final t = s.teams[team]!;
            t.score = (t.score + e.delta!).clamp(0, 999).toInt();
            final round = s.openRound;
            if (round != null && round.team == team) {
              round.endOwn = t.score < round.startOwn ? round.startOwn : t.score;
            }
            if (_isComplete(s)) {
              final home = s.teams[Team.home]!.score;
              final away = s.teams[Team.away]!.score;
              s.openRound?.close(home + away);
              s.openRound = null;
            } else if (s.openRound == null && s.servingTeam != null) {
              // The correction reopened a finished set: serving carries on.
              _openRound(s, s.servingTeam!);
            }
            break;
          }

        case EventType.newSet:
          {
            final home = s.teams[Team.home]!;
            final away = s.teams[Team.away]!;

            if (_isComplete(s)) {
              if (home.score > away.score) {
                home.setsWon++;
              } else {
                away.setsWon++;
              }
            }
            s.setHistory.add(
              "Set ${s.currentSet}: Home ${home.score} - ${away.score} Away",
            );

            s.currentSet++;
            home.startSet(homeTeamSheet.startingLineup);
            away.startSet(awayTeamSheet.startingLineup);
            s.openRound = null;
            s.changeDone = false;
            final prev = s.currentSet - 1;
            if (s.currentSet == _maxSets) {
              // Deciding set: a new coin toss, so sides and first serve are
              // chosen again.
              s.servingTeam = null;
              s.sidesChosen = false;
              s.leftTeam = s.startLeft[prev] ?? Team.home;
            } else {
              // Any other set: the teams swap sides and the team that did not
              // serve first last set serves first.
              final left = (s.startLeft[prev] ?? Team.home).other;
              final first = (s.firstServers[prev] ?? Team.home).other;
              s.startLeft[s.currentSet] = left;
              s.leftTeam = left;
              s.sidesChosen = true;
              s.firstServers[s.currentSet] = first;
              s.servingTeam = first;
              _openRound(s, first);
            }
            break;
          }
      }
    }
    return s;
  }

  // ---------------------------------------------------------------------------
  // Rules
  // ---------------------------------------------------------------------------

  int get _maxSets => _matchMode == MatchMode.localLeague3Set ? 3 : 5;

  int _targetFor(int setNumber) =>
      setNumber == _maxSets ? _rules.decidingSetPoints : _rules.pointsPerSet;

  bool _isComplete(_Derived s) {
    final home = s.teams[Team.home]!.score;
    final away = s.teams[Team.away]!.score;
    final target = _targetFor(s.currentSet);
    // Every set is won by 2, unless the rules say the first team to the
    // target wins it.
    return (home >= target || away >= target) &&
        (home - away).abs() >= (_rules.winByTwo ? 2 : 1);
  }

  /// Starts a new service round for [team], who is about to serve.
  void _openRound(_Derived s, Team team) {
    final t = s.teams[team]!;
    final o = s.teams[team.other]!;
    final round = _Round(
      setNumber: s.currentSet,
      team: team,
      position: t.serviceSlot + 1,
      server: t.onCourt[0],
      startOwn: t.score,
      opponentScore: o.score,
    );
    s.rounds.add(round);
    s.openRound = round;
  }

  MatchMode get matchMode => _matchMode;

  /// True once anything has been recorded; the format is locked from then on.
  bool get matchStarted => _events.isNotEmpty;

  /// Changes the match format. Ignored once the match has started, because it
  /// would change set targets and who has won.
  /// Also ignored if the chosen scoresheet has no room for that many sets:
  /// the paper sheet decides (see [setScoresheetFormat]).
  Future<void> setMatchMode(MatchMode mode) async {
    if (matchStarted) return;
    if (!_sheetFormat.fits(_setsIn(mode))) return;
    _matchMode = mode;
    _s = _replay();
    notifyListeners();
    await _saveSettings();
    await _save();
  }

  /// Which paper sheet the PDF is drawn on.
  ScoresheetFormat get scoresheetFormat => _sheetFormat;

  static int _setsIn(MatchMode mode) =>
      mode == MatchMode.localLeague3Set ? 3 : 5;

  static MatchMode _modeFor(int sets) =>
      sets == 3 ? MatchMode.localLeague3Set : MatchMode.nationalLeague5Set;

  /// True if [format] can be chosen now: before the match any sheet can
  /// (it sets the number of sets to fit), during it only one with room for
  /// the match being played.
  bool canUseScoresheet(ScoresheetFormat format) =>
      !matchStarted || format.fits(_maxSets);

  /// Chooses the paper sheet. Each sheet only has room for certain match
  /// lengths, so if it can't hold the current number of sets, the number of
  /// sets changes to fit it. Once the match has started, only a sheet with
  /// room for it can be chosen.
  Future<void> setScoresheetFormat(ScoresheetFormat format) async {
    if (format == _sheetFormat || !canUseScoresheet(format)) return;
    _sheetFormat = format;
    if (!format.fits(_maxSets)) {
      _matchMode = _modeFor(format.setCounts.first);
      _s = _replay();
    }
    notifyListeners();
    await _saveSettings();
    await _save();
  }

  /// The rules in force: points per set, deciding set, time-outs, subs.
  MatchRules get rules => _rules;

  /// Number of sets in the match (3 or 5, from the format).
  int get maxSets => _maxSets;

  /// Changes the rules. Ignored once the match has started, because it would
  /// change who has won what.
  Future<void> setRules(MatchRules rules) async {
    if (matchStarted) return;
    _rules = rules.clamped();
    _s = _replay();
    notifyListeners();
    await _saveSettings();
    await _save();
  }

  void _restoreSettings(SharedPreferences prefs) {
    final raw = prefs.getString(_settingsKey);
    if (raw == null) return;
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final mode = data['mode'];
      if (mode is String) _matchMode = MatchMode.values.byName(mode);
      final rules = data['rules'];
      if (rules is Map<String, dynamic>) _rules = MatchRules.fromJson(rules);
      _sheetFormat = ScoresheetFormat.fromName(data['sheet']);
      // Settings saved before the sheet decided the number of sets may not
      // match. Keep the number of sets (a saved match depends on it) and
      // pick a sheet that has room for it.
      if (!_sheetFormat.fits(_maxSets)) {
        _sheetFormat = ScoresheetFormat.firstFitting(_maxSets);
      }
    } catch (e) {
      debugPrint('SpikeScore: could not restore settings: $e');
    }
  }

  Future<void> _saveSettings() async {
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    await prefs.setString(
      _settingsKey,
      jsonEncode({
        'mode': _matchMode.name,
        'rules': _rules.toJson(),
        'sheet': _sheetFormat.name,
      }),
    );
  }

  bool get isDecidingSet => _s.currentSet == _maxSets;
  int get targetPoints => _targetFor(_s.currentSet);
  bool get isSetComplete => _isComplete(_s);

  Team? get winningTeam {
    if (!isSetComplete) return null;
    return scoreOf(Team.home) > scoreOf(Team.away) ? Team.home : Team.away;
  }

  /// Set wins needed to win the match (2 for 3-set, 3 for 5-set).
  int get requiredSetsToWin => _matchMode == MatchMode.localLeague3Set ? 2 : 3;

  bool get isMatchComplete {
    final home = setsWonOf(Team.home) + (winningTeam == Team.home ? 1 : 0);
    final away = setsWonOf(Team.away) + (winningTeam == Team.away ? 1 : 0);
    return home >= requiredSetsToWin || away >= requiredSetsToWin;
  }

  // ---------------------------------------------------------------------------
  // Read-only state for the UI
  // ---------------------------------------------------------------------------

  _TeamState _ts(Team team) => _s.teams[team]!;

  int get currentSet => _s.currentSet;

  int scoreOf(Team team) => _ts(team).score;
  int setsWonOf(Team team) => _ts(team).setsWon;
  int timeOutsOf(Team team) => _ts(team).timeOuts;
  int subCountOf(Team team) => _ts(team).subCount;

  int get homeScore => scoreOf(Team.home);
  int get awayScore => scoreOf(Team.away);
  int get homeSetsWon => setsWonOf(Team.home);
  int get awaySetsWon => setsWonOf(Team.away);
  int get homeTimeOuts => timeOutsOf(Team.home);
  int get awayTimeOuts => timeOutsOf(Team.away);
  int get homeSubCount => subCountOf(Team.home);
  int get awaySubCount => subCountOf(Team.away);

  List<String> get setHistory => List.unmodifiable(_s.setHistory);

  /// False once the officials have started signing the finished match: a
  /// referee override has to unlock it first.
  bool get canUndo => _events.isNotEmpty && !isSignedOff;

  /// Everything that has happened so far, in order (read-only).
  List<MatchEvent> get events => List.unmodifiable(_events);

  /// Free-text notes from the Notes screen (printed in the REMARKS box).
  String get notes => _notes;

  /// Saves the notes. Nothing on screen depends on them, so listeners are not
  /// told; that keeps this safe to call while a screen is closing.
  Future<void> setNotes(String text) async {
    _notes = text;
    await _save();
  }

  /// Drawn signatures collected on the sign-off screen, by slot id.
  Map<String, List<List<List<double>>>> get signatures =>
      Map.unmodifiable(_signatures);

  /// Saves a drawn signature for [slotId]. Signatures are not match events,
  /// so undo never touches them.
  Future<void> setSignature(
    String slotId,
    List<List<List<double>>> strokes,
  ) async {
    if (strokes.isEmpty) return;
    if (isSignatureLocked(slotId)) return;
    _signatures[slotId] = strokes;
    notifyListeners();
    await _save();
  }

  Future<void> clearSignature(String slotId) async {
    if (isSignatureLocked(slotId)) return;
    if (_signatures.remove(slotId) == null) return;
    notifyListeners();
    await _save();
  }

  // ---------------------------------------------------------------------------
  // Serving & rotation
  // ---------------------------------------------------------------------------

  Team? get servingTeam => _s.servingTeam;

  /// True until the scorer picks who serves first. This only happens at the
  /// first set and the deciding set (the coin tosses): in every other set the
  /// team that didn't serve first last set serves first, automatically.
  /// Points can't be scored until then.
  bool get needsFirstServe => _s.servingTeam == null;

  /// True at the first set and the deciding set until the scorer picks which
  /// team is on the left. Other sets swap sides automatically.
  bool get needsSides => !_s.sidesChosen;

  /// The team on the left of the scoreboard right now. Swaps by itself between
  /// sets, and in the deciding set when a team reaches 8 points.
  Team get leftTeam => _s.leftTeam;
  Team get rightTeam => _s.leftTeam.other;

  /// Set number -> the team that was on the left when that set started.
  Map<int, Team> get startingLeft => Map.unmodifiable(_s.startLeft);

  /// Set number -> the team that served first in that set.
  Map<int, Team> get firstServers => Map.unmodifiable(_s.firstServers);

  /// Choose which team is on the left (first set and deciding set only).
  Future<void> chooseSides(Team leftTeam) async {
    if (!needsSides) return;
    await _record(MatchEvent(EventType.sides, team: leftTeam));
  }

  Player _playerFor(Team team, int number) =>
      sheetOf(team).roster.firstWhere((p) => p.number == number);

  /// The player currently serving (position I of the serving team).
  Player? get currentServer {
    final team = _s.servingTeam;
    if (team == null) return null;
    return _playerFor(team, _ts(team).onCourt[0]);
  }

  /// Who will be serving for [team] if it wins the next rally. For the
  /// serving team that is the current server; for the receiving team it is
  /// the player in position II, who rotates into position I.
  Player? serverIfWins(Team team) {
    final serving = _s.servingTeam;
    if (serving == null) return null;
    return _playerFor(team, _ts(team).onCourt[team == serving ? 0 : 1]);
  }

  /// Every service round of the match so far, in order, across all sets.
  List<ServiceRound> get serviceRounds =>
      [for (final r in _s.rounds) r.toPublic()];

  /// Service rounds for one team in one set (default: the current set), in
  /// the order they happened.
  List<ServiceRound> serviceRoundsFor(Team team, {int? setNumber}) {
    final n = setNumber ?? _s.currentSet;
    return [
      for (final r in _s.rounds)
        if (r.team == team && r.setNumber == n) r.toPublic()
    ];
  }

  /// Choose which team serves first in the current set.
  Future<void> chooseFirstServe(Team team) async {
    if (!needsFirstServe) return;
    await _record(MatchEvent(EventType.firstServe, team: team));
  }

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  Future<void> scorePoint(Team team) async {
    if (needsFirstServe || isSetComplete || isSignedOff) return;
    await _record(MatchEvent(EventType.point, team: team));
  }

  Future<bool> takeTimeout(Team team) async {
    if (isSignedOff) return false;
    if (timeOutsOf(team) >= _rules.timeOutsPerSet) return false;
    await _record(MatchEvent(EventType.timeout, team: team));
    return true;
  }

  Future<void> startNewSet() async {
    if (!isSetComplete || isMatchComplete) return;
    await _record(const MatchEvent(EventType.newSet));
  }

  Future<void> undo() async {
    if (!canUndo) return;
    _events.removeLast();
    _s = _replay();
    notifyListeners();
    await _save();
  }

  Future<void> resetMatch() async {
    _events.clear();
    _signatures.clear();
    _notes = '';
    _preMatchWaived = false;
    _mvp.clear();
    _overrides.clear();
    _s = _replay();
    notifyListeners();
    await _save();
  }

  /// Replaces the current match with a finished example match, so someone
  /// trying the app can see a whole game (and its summary) straight away.
  /// The same match every time: rallies, a few time-outs and a substitution
  /// for each team, starting about an hour and a quarter ago. Keeps the
  /// settings.
  Future<void> loadPracticeMatch({int seed = 13}) async {
    final random = Random(seed);
    final end = _clock();
    var at = end.subtract(const Duration(minutes: 75));
    final events = <MatchEvent>[];

    void add(MatchEvent e, {int seconds = 0}) {
      at = at.add(Duration(seconds: seconds));
      events.add(e.stamped(at));
      _events
        ..clear()
        ..addAll(events);
      _s = _replay();
    }

    _signatures.clear();
    _notes = '';
    _preMatchWaived = false;
    _mvp.clear();
    _overrides.clear();
    _events.clear();
    _s = _replay();

    add(const MatchEvent(EventType.sides, team: Team.home));
    add(const MatchEvent(EventType.firstServe, team: Team.home), seconds: 30);
    var subsDone = false;
    // Plenty for any rules the settings allow; the loop stops at match end.
    for (var guard = 0; guard < 2000 && !isMatchComplete; guard++) {
      if (isSetComplete) {
        add(const MatchEvent(EventType.newSet), seconds: 180);
        if (needsSides) {
          add(const MatchEvent(EventType.sides, team: Team.away), seconds: 30);
        }
        if (needsFirstServe) {
          add(const MatchEvent(EventType.firstServe, team: Team.away), seconds: 20);
        }
        continue;
      }
      // A team three or more behind sometimes calls a time-out.
      for (final team in Team.values) {
        final behind = scoreOf(team.other) - scoreOf(team);
        if (behind >= 3 && canTakeTimeoutIn(team) && random.nextInt(4) == 0) {
          add(MatchEvent(EventType.timeout, team: team), seconds: 30);
        }
      }
      // One change each in the middle of set 2.
      if (!subsDone && currentSet == 2 && homeScore + awayScore >= 18) {
        for (final team in Team.values) {
          if (!canTakeSub(team)) continue;
          final off = _ts(team).onCourt[2];
          final bench = getEligibleBenchPlayers(team, off);
          if (bench.isEmpty) continue;
          add(MatchEvent(EventType.sub,
                  team: team, playerOff: off, playerOn: bench.first.number),
              seconds: 20);
        }
        subsDone = true;
      }
      // The home team is a little stronger, and the server wins a bit less
      // often than the receiver, as in real play.
      final server = servingTeam ?? Team.home;
      final homeChance = 0.53 + (server == Team.home ? -0.06 : 0.06);
      final winner = random.nextDouble() < homeChance ? Team.home : Team.away;
      add(MatchEvent(EventType.point, team: winner), seconds: 22 + random.nextInt(25));
    }

    notifyListeners();
    await _save();
  }

  bool canTakeTimeoutIn(Team team) => timeOutsOf(team) < _rules.timeOutsPerSet;

  // ---------------------------------------------------------------------------
  // Signing in two stages, and what it locks
  // ---------------------------------------------------------------------------

  /// True if the team sheet lists a coach (role C) for [team].
  bool hasCoach(Team team) =>
      (officials[team] ?? const []).any((o) => o.role.toUpperCase() == 'C');

  /// Signed before the first rally, to confirm the team sheets: each captain,
  /// and each coach if the team has one (the SIGNATURES box).
  List<String> get preMatchSlots => [
        for (final t in Team.values) ...[
          SignatureSlots.captain(t),
          if (hasCoach(t)) SignatureSlots.coach(t),
        ],
      ];

  /// Signed once the match is over (the APPROVAL table).
  static final List<String> postMatchSlots = [
    SignatureSlots.ref1,
    SignatureSlots.ref2,
    SignatureSlots.scorer,
    SignatureSlots.assistantScorer,
    ...SignatureSlots.lineJudges,
    SignatureSlots.approvalCaptain(Team.home),
    SignatureSlots.approvalCaptain(Team.away),
  ];

  static bool isPostMatchSlot(String slotId) => postMatchSlots.contains(slotId);

  /// The signatures play waits for: the two captains. Coaches aren't always
  /// there at the start, so they can sign but play doesn't wait for them.
  static final List<String> requiredPreMatchSlots = [
    for (final t in Team.values) SignatureSlots.captain(t),
  ];

  bool get preMatchSigned =>
      requiredPreMatchSlots.every(_signatures.containsKey);

  /// True once a rally, time-out or substitution has been recorded.
  bool get playHasStarted => _events.any((e) =>
      e.type == EventType.point ||
      e.type == EventType.timeout ||
      e.type == EventType.sub);

  /// True if a referee let the match start without the pre-match signatures.
  bool get preMatchWaived => _preMatchWaived;

  /// After the first coin toss (sides and first serve), play waits until the
  /// two captains have signed to confirm the team sheets, or a
  /// referee lets the match go ahead without them.
  bool get awaitingPreMatchSignatures =>
      !isLite &&
      _s.currentSet == 1 &&
      !needsSides &&
      !needsFirstServe &&
      !playHasStarted &&
      !preMatchSigned &&
      !_preMatchWaived;

  /// True once the match is over and anyone has signed the APPROVAL table.
  /// Scoring, time-outs, subs and undo are then locked until a referee
  /// override unlocks the sheet (which wipes those signatures).
  bool get isSignedOff =>
      !isLite &&
      isMatchComplete && postMatchSlots.any(_signatures.containsKey);

  /// Pre-match signatures can't be redone or removed once play has started;
  /// a missing one can still be added.
  bool isSignatureLocked(String slotId) =>
      !isPostMatchSlot(slotId) &&
      playHasStarted &&
      _signatures.containsKey(slotId);

  // ---------------------------------------------------------------------------
  // Referee override
  // ---------------------------------------------------------------------------

  /// Referee override: changes [team]'s score in the current set by [delta]
  /// (+1 or -1 per tap), for example to take off points won with an illegal
  /// player. A signed-off sheet is unlocked (its approval signatures wiped)
  /// and a line is added to the remarks.
  Future<void> adjustScore(Team team, int delta,
      {required String referee, SignatureInk? ink}) async {
    if (delta == 0 || needsFirstServe) return;
    if (scoreOf(team) + delta < 0) return;
    final before = '${scoreOf(Team.home)}:${scoreOf(Team.away)}';
    _clearPostMatchSignatures();
    await _record(MatchEvent(EventType.scoreAdjust, team: team, delta: delta));
    final sign = delta > 0 ? '+$delta' : '$delta';
    _addRemark(referee, ink,
        'set ${_s.currentSet}, ${sheetOf(team).teamName} $sign pt, score '
        '$before -> ${scoreOf(Team.home)}:${scoreOf(Team.away)} (home:away).');
    notifyListeners();
    await _save();
  }

  /// Referee override: play can start without the pre-match signatures.
  Future<void> waivePreMatchSignatures(
      {required String referee, SignatureInk? ink}) async {
    if (_preMatchWaived) return;
    _preMatchWaived = true;
    final missing =
        requiredPreMatchSlots.where((id) => !_signatures.containsKey(id));
    _addRemark(referee, ink,
        'match started without captain signatures (${missing.length} missing).');
    notifyListeners();
    await _save();
  }

  /// Referee override: unlocks a signed-off match so it can be changed. The
  /// APPROVAL signatures are wiped, since they no longer match the sheet.
  Future<void> unlockSignedSheet({required String referee, SignatureInk? ink}) async {
    if (!isSignedOff) return;
    _clearPostMatchSignatures();
    _addRemark(referee, ink, 'signed sheet unlocked for a correction; '
        'approval signatures cleared.');
    notifyListeners();
    await _save();
  }

  // ---------------------------------------------------------------------------
  // Most valuable players
  // ---------------------------------------------------------------------------

  /// The MVP of [team], if one has been chosen.
  int? mvpOf(Team team) => _mvp[team];

  /// Everyone on [team] who was on court at some point: the starters and
  /// anyone who came on as a substitute.
  List<Player> playersWhoPlayed(Team team) {
    final numbers = <int>{
      ...sheetOf(team).startingLineup,
      for (final e in _events)
        if (e.type == EventType.sub && e.team == team && e.playerOn != null)
          e.playerOn!,
    };
    return [
      for (final p in sheetOf(team).roster)
        if (numbers.contains(p.number)) p
    ];
  }

  /// Records [player] as [team]'s MVP. Only once the match is over, and only
  /// a player who played. The opposing captain picks it and then signs, so a
  /// new pick wipes that captain's approval signature.
  Future<void> setMvp(Team team, int player) async {
    if (!isMatchComplete) return;
    if (!playersWhoPlayed(team).any((p) => p.number == player)) return;
    if (_mvp[team] == player) return;
    _mvp[team] = player;
    _signatures.remove(SignatureSlots.approvalCaptain(team.other));
    notifyListeners();
    await _save();
  }

  void _clearPostMatchSignatures() {
    for (final id in postMatchSlots) {
      _signatures.remove(id);
    }
  }

  void _addRemark(String referee, SignatureInk? ink, String text) {
    final t = _clock();
    String two(int n) => n.toString().padLeft(2, '0');
    _overrides.add(RefereeOverride(
      'Ref override (${referee.replaceAll('referee', 'ref')}, '
      '${two(t.hour)}:${two(t.minute)}): $text',
      ink ?? const [],
    ));
  }

  /// Every referee override so far, oldest first. Each goes in the REMARKS
  /// box after the notes, with the referee's signature beside it.
  List<RefereeOverride> get overrides => List.unmodifiable(_overrides);

  // ---------------------------------------------------------------------------
  // Substitutions
  // ---------------------------------------------------------------------------

  bool canTakeSub(Team team) => subCountOf(team) < _rules.subsPerSet;

  /// Players on court, in court-position order (I, II, III, IV, V, VI).
  List<Player> getOnCourtPlayers(Team team) =>
      _ts(team).onCourt.map((n) => _playerFor(team, n)).toList();

  int getSubCountForPlayer(Team team, int playerNum) =>
      _ts(team).pairSubCounts[playerNum] ?? 0;

  bool isPositionExhausted(Team team, int playerNum) =>
      getSubCountForPlayer(team, playerNum) >= 2;

  Player? getLockedSubPartner(Team team, int playerOffNum) {
    final partnerNum = _ts(team).subPairs[playerOffNum];
    if (partnerNum == null) return null;
    return _playerFor(team, partnerNum);
  }

  List<Player> getEligibleBenchPlayers(Team team, int playerOffNum) {
    final t = _ts(team);

    // A player who has been subbed once must be replaced by their partner.
    final lockedPartner = getLockedSubPartner(team, playerOffNum);
    if (lockedPartner != null && getSubCountForPlayer(team, playerOffNum) == 1) {
      return [lockedPartner];
    }

    // Otherwise: anyone on the bench who isn't already tied to someone else.
    return sheetOf(team)
        .roster
        .where((p) =>
            !t.onCourt.contains(p.number) && !t.subPairs.containsKey(p.number))
        .toList();
  }

  Future<void> executeSubstitution(
    Team team,
    int playerOffNum,
    int playerOnNum,
  ) async {
    // The engine enforces the rules itself, so a stale or double tap can't
    // record an impossible sub.
    if (isSignedOff) return;
    if (!canTakeSub(team)) return;
    if (isPositionExhausted(team, playerOffNum)) return;
    if (!_ts(team).onCourt.contains(playerOffNum)) return;
    final allowed = getEligibleBenchPlayers(team, playerOffNum);
    if (!allowed.any((p) => p.number == playerOnNum)) return;

    await _record(
      MatchEvent(
        EventType.sub,
        team: team,
        playerOff: playerOffNum,
        playerOn: playerOnNum,
      ),
    );
  }
}

/// A drawn signature: strokes of [x, y] points, each 0 to 1 across the pad.
typedef SignatureInk = List<List<List<double>>>;

/// One referee override: the line for the REMARKS box and the signature of
/// the referee who authorised it (empty if none was taken).
class RefereeOverride {
  final String text;
  final SignatureInk ink;
  const RefereeOverride(this.text, this.ink);

  Map<String, dynamic> toJson() => {'text': text, 'ink': ink};

  factory RefereeOverride.fromJson(Map<String, dynamic> j) => RefereeOverride(
        j['text'] as String? ?? '',
        [
          for (final stroke in (j['ink'] as List? ?? const []))
            [
              for (final p in stroke as List)
                [for (final n in p as List) (n as num).toDouble()]
            ]
        ],
      );
}
