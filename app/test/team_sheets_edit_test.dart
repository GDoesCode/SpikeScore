import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:spikescore/demo_data.dart';
import 'package:spikescore/match_engine.dart';
import 'package:spikescore/screens/team_editor_screen.dart';
import 'package:spikescore/screens/team_import_screen.dart';
import 'package:spikescore/screens/team_sheets_screen.dart';
import 'package:spikescore/team_csv.dart';

const templateCsv = '''team_id,shirt_number,player_name,position,is_libero,is_captain,starting_position
rockets,1,A. Smith,Setter,false,true,1
rockets,3,B. Jones,Outside Hitter,false,false,2
rockets,5,C. Davies,Middle Blocker,false,false,3
rockets,7,D. Evans,Opposite,false,false,4
rockets,9,E. Taylor,Outside Hitter,false,false,5
rockets,11,F. Thomas,Middle Blocker,false,false,6
rockets,2,G. Roberts,,true,false,
spikers,4,H. Walker,,,,
spikers,6,J. Wilson,,,,
spikers,8,K. Wright,,,,
spikers,10,L. Thompson,,,,
spikers,12,M. White,,,,
spikers,14,N. Hughes,,,,
''';

DemoTeam team(String id, List<int> numbers) => DemoTeam.fromJson({
      'id': id,
      'name': 'Team $id',
      'players': [for (final n in numbers) {'number': n, 'name': 'P$n'}],
    });

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<MatchEngine> engine({bool lite = false}) async =>
      MatchEngine(prefs: await SharedPreferences.getInstance(), lite: lite);

  group('TeamCsv', () {
    test('reads the SpikeScore template, with liberos and service order', () {
      final r = TeamCsv.read(templateCsv);
      expect(r.problems, isEmpty);
      expect(r.teams.map((t) => t.id), ['rockets', 'spikers']);
      final rockets = r.teams.first;
      expect(rockets.sheet.roster, hasLength(7));
      expect(rockets.sheet.roster.last.position, 'Libero');
      expect(rockets.sheet.startingLineup, [1, 3, 5, 7, 9, 11]);
      // No starting positions: the first six non-liberos.
      expect(r.teams.last.sheet.startingLineup, [4, 6, 8, 10, 12, 14]);
      expect(r.teams.last.sheet.roster.first.position, 'Player');
    });

    test('takes other column names, quotes, semicolons and split names', () {
      final csv = StringBuffer('Team;No.;First Name;Surname\r\n');
      for (var n = 1; n <= 6; n++) {
        csv.write('"Reading Rockets";#$n;"Ann ""A""";Smith$n\r\n');
      }
      final r = TeamCsv.read(csv.toString());
      expect(r.problems, isEmpty);
      expect(r.teams.single.name, 'Reading Rockets');
      expect(r.teams.single.id, 'reading-rockets');
      expect(r.teams.single.sheet.roster.first.name, 'Ann "A" Smith1');
    });

    test('without a team column the whole file is one team', () {
      final csv = 'number,name\n${[for (var n = 1; n <= 6; n++) '$n,P$n'].join('\n')}';
      final r = TeamCsv.read(csv, singleTeamName: 'Guests');
      expect(r.teams.single.name, 'Guests');
    });

    test('re-importing a team by name keeps its id', () {
      final csv = 'team,number,name\n${[for (var n = 1; n <= 6; n++) 'Team x,$n,P$n'].join('\n')}';
      final r = TeamCsv.read(csv, existing: [team('x', [1, 2, 3, 4, 5, 6])]);
      expect(r.teams.single.id, 'x');
    });

    test('explains what it skipped', () {
      final r = TeamCsv.read('team,number,name\nA,,Nobody\nA,1,One\nA,1,Again\n');
      final a = r.teams.single;
      expect(a.ready, isFalse);
      expect(a.squad, ['Nobody']);
      expect(r.problems.first, contains('Again was left out'));
      expect(r.problems.last, contains('only 1 players have shirt numbers'));
      expect(TeamCsv.read('team,name\nA,B').problems.single, contains('No shirt number'));
      expect(TeamCsv.read('').problems.single, contains('empty'));
    });

    test("reads VolleyZone's roster export pasted from Excel", () {
      // Made-up people in the PlayersOfficials sheet's columns.
      const head = 'Volleyball England ID\tFirst Name\tLast Name\tGender\tMembership Type\t'
          'Team Role\tPosition\tJersey Number\tPanel ID\tClub Type\tClub Name\tPanel\tTeam\tAge Grade';
      String row(String first, String role, String pos, String no, {String club = 'Testville VC ', String team = "Men's 1", String panel = '111'}) =>
          'VE1\t$first\tTest\tMale\tAdult Player\t$role\t$pos\t$no\t$panel\tClub\t$club\tTV M1\t$team\tAdult Open';
      final csv = [
        head,
        row('Cap', 'Player', 'Captain, Libero', '1'),
        for (var n = 2; n <= 7; n++) row('P$n', 'Player', n == 2 ? 'Outside' : '', '$n'),
        row('Late', 'Player', '', ''),
        row('Coachy', 'Team Official', 'Coach', '0'),
        row('Sec', 'Team Official', 'Team Secretary', '0'),
        row('Solo', 'Player', '', '', team: 'Women', panel: '222'),
      ].join('\r\n');
      final r = TeamCsv.read(csv);
      final men = r.teams.first;
      expect(men.id, '111');
      expect(men.name, "Testville VC Men's 1", reason: 'club + team, as in the fixtures');
      expect(men.ready, isTrue);
      expect(men.sheet.roster, hasLength(7));
      expect(men.sheet.roster.first.position, 'Libero');
      expect(men.sheet.roster[1].position, 'Outside Hitter');
      expect(men.sheet.startingLineup, [2, 3, 4, 5, 6, 7]);
      expect(men.squad, ['Late Test']);
      expect(men.officials.map((o) => '${o.role} ${o.name}'), ['C Coachy Test']);
      final women = r.teams.last;
      expect(women.ready, isFalse);
      expect(women.squad, ['Solo Test']);
    });
  });

  group('MatchEngine team library', () {
    test('editing a playing team changes the sheet and is kept on the phone', () async {
      final e = await engine();
      e.ensureTeamLibrary();
      final home = e.teamById(e.homeTeamId)!;
      final edited = DemoTeam.fromJson({
        ...home.toJson(),
        'name': 'Emergency FC',
        'players': [for (var n = 20; n < 27; n++) {'number': n, 'name': 'E$n'}],
        'startingLineup': [26, 25, 24, 23, 22, 21],
      });
      expect(await e.saveTeam(edited), isTrue);
      expect(e.homeTeamSheet.teamName, 'Emergency FC');
      expect(e.homeTeamSheet.startingLineup, [26, 25, 24, 23, 22, 21]);

      final again = await engine();
      expect(again.homeTeamSheet.teamName, 'Emergency FC');
      expect(again.teamsEditedInApp, isTrue);
      expect(again.teamLibrary, hasLength(2));
    });

    test('import, choose the teams, and the saved match survives a restart', () async {
      final e = await engine();
      expect(await e.importTeams(TeamCsv.read(templateCsv).teams), 2);
      expect(await e.chooseTeams('spikers', 'rockets'), isTrue);
      expect(e.homeTeamSheet.teamName, 'spikers');
      expect(e.awayTeamSheet.teamName, 'rockets');
      await e.chooseSides(Team.home);

      final again = await engine();
      expect(again.homeTeamSheet.teamName, 'spikers');
      expect(again.matchStarted, isTrue, reason: 'same teams, so the match is kept');
    });

    test('the playing teams lock once the match starts; others stay editable', () async {
      final e = await engine();
      await e.importTeams([team('x', [1, 2, 3, 4, 5, 6])]);
      await e.chooseSides(Team.home);
      expect(e.canEditTeam(e.homeTeamId), isFalse);
      expect(e.canChooseTeams, isFalse);
      expect(await e.saveTeam(e.teamById(e.homeTeamId)!), isFalse);
      expect(await e.chooseTeams('x', e.awayTeamId!), isFalse);
      expect(await e.saveTeam(team('x', [7, 8, 9, 10, 11, 12])), isTrue);
      expect(await e.deleteTeam(e.homeTeamId!), isFalse);
      expect(await e.deleteTeam('x'), isTrue);
    });

    test('going back to the data file forgets the saved teams', () async {
      final e = await engine();
      await e.importTeams([team('x', [1, 2, 3, 4, 5, 6])]);
      await e.chooseTeams('x', e.awayTeamId!);
      expect(e.homeTeamSheet.teamName, 'Team x');
      expect(await e.forgetTeamChanges(), isTrue);
      expect(e.teamsEditedInApp, isFalse);
      expect((await engine()).homeTeamSheet.teamName, isNot('Team x'));
    });

    test('a team without enough shirt numbers can be kept but not played', () async {
      final e = await engine();
      final r = TeamCsv.read('team,number,name\nX,1,One\nX,,Two\n');
      expect(await e.importTeams(r.teams), 1);
      expect(await e.chooseTeams('x', e.awayTeamId!), isFalse);
      final again = await engine();
      expect(again.teamById('x')?.squad, ['Two']);
    });

    test('Lite has no team sheets to edit', () async {
      final e = await engine(lite: true);
      expect(e.canEditTeam(null), isFalse);
      expect(e.canChooseTeams, isFalse);
    });
  });

  group('screens', () {
    Widget app(MatchEngine e, Widget home) => ChangeNotifierProvider<MatchEngine>.value(
          value: e,
          child: MaterialApp(home: home),
        );

    testWidgets('add a team by hand', (t) async {
      t.view.physicalSize = const Size(1000, 2000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final e = await engine();
      await t.pumpWidget(app(e, const TeamSheetsScreen()));
      await t.tap(find.byKey(const Key('add-team')));
      await t.pumpAndSettle();
      expect(find.byType(TeamEditorScreen), findsOneWidget);

      await t.enterText(find.byKey(const Key('team-name')), 'Late Arrivals');
      for (var i = 0; i < 6; i++) {
        await t.enterText(find.byKey(Key('player-number-$i')), '${i + 10}');
        await t.enterText(find.byKey(Key('player-name-$i')), 'Player ${i + 10}');
      }
      await t.tap(find.byKey(const Key('save-team')));
      await t.pumpAndSettle();
      expect(find.textContaining('Pick six different starters'), findsOneWidget);

      await t.tap(find.byKey(const Key('fill-lineup')));
      await t.pump();
      await t.tap(find.byKey(const Key('save-team')));
      await t.pumpAndSettle();
      expect(find.byType(TeamEditorScreen), findsNothing);
      final added = e.teamLibrary.firstWhere((x) => x.name == 'Late Arrivals');
      expect(added.sheet.startingLineup, [10, 11, 12, 13, 14, 15]);
      expect(find.text('Late Arrivals'), findsOneWidget);
    });

    testWidgets('import from pasted CSV', (t) async {
      t.view.physicalSize = const Size(1000, 2000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final e = await engine();
      await t.pumpWidget(app(e, const TeamImportScreen()));
      await t.enterText(find.byKey(const Key('csv-text')), templateCsv);
      await t.tap(find.byKey(const Key('check-csv')));
      await t.pump();
      expect(find.text('rockets'), findsOneWidget);
      await t.tap(find.byKey(const Key('import-csv')));
      await t.pumpAndSettle();
      expect(e.teamById('spikers'), isNotNull);
    });
  });
}
