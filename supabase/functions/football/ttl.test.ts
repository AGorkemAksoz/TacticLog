// Cache-expiry policy tests: how a fixture-list payload classifies into a
// TTL class and what the effective seconds end up being (see _shared/ttl.ts).

import { test } from "node:test";
import assert from "node:assert/strict";

import { classifyFixtureStatus, ttlSecondsFor, DEFAULT_TTL_SECONDS } from "../_shared/ttl.ts";

const row = (short: string) => ({ fixture: { status: { short } } });

test("a fixture list with any live row classifies as live", () => {
  // The list answers every enabled competition at once; one late-kickoff
  // game at 22:00 must not be starved by earlier finished fixtures, and one
  // in-play game must keep the whole day's list refreshing.
  const payload = [row("FT"), row("NS"), row("1H")];
  assert.equal(classifyFixtureStatus(payload), "live");
});

test("a fixture list classifies finished only when every row is finished", () => {
  assert.equal(classifyFixtureStatus([row("FT"), row("AET"), row("PEN")]), "finished");
  assert.equal(classifyFixtureStatus([row("FT"), row("NS")]), "scheduled");
});

test("the first row no longer decides the class", () => {
  // Regression: classification used to read payload[0] only, so a finished
  // early kick-off pinned a day containing live matches to a 1-hour TTL.
  const payload = [row("FT"), row("2H")];
  assert.equal(classifyFixtureStatus(payload), "live");
  assert.equal(ttlSecondsFor("fixtures", payload, undefined, {}), 300);
});

test("an empty list keeps the base TTL", () => {
  assert.equal(classifyFixtureStatus([]), undefined);
  assert.equal(ttlSecondsFor("fixtures", [], undefined, {}), DEFAULT_TTL_SECONDS.fixtures);
});

test("fixture-list TTL classification watches only the supported competitions", () => {
  // The day response carries every league the provider key exposes, but
  // TacticLog only delivers its enabled competitions. A live match in a
  // competition nobody sees must not pin the shared day cache to the
  // 5-min live TTL — and an all-finished supported day must not be held
  // open by a third-division game still running.
  const row = (leagueID: number, short: string) => ({ league: { id: leagueID }, fixture: { status: { short } } });
  assert.equal(classifyFixtureStatus([row(39, "FT"), row(39, "NS"), row(71, "1H")]), "scheduled");
  assert.equal(classifyFixtureStatus([row(2, "FT"), row(203, "AET"), row(55, "1H")]), "finished");
  // Supported rows still decide both directions; rows without a league id
  // (single-fixture payloads) always count.
  assert.equal(classifyFixtureStatus([row(39, "1H"), row(71, "FT")]), "live");
  assert.equal(classifyFixtureStatus([{ fixture: { status: { short: "2H" } } }]), "live");
  // No supported rows at all: nothing to say, base TTL answers.
  assert.equal(classifyFixtureStatus([row(88, "1H")]), undefined);
});

test("live operations cache at most one upstream call per five minutes", () => {
  // The app polls live fixtures once a minute; with a 300 s server TTL a
  // two-hour live match costs ≤ 25 API-Football units, fitting the free plan
  // while one shared cache serves every user.
  const live = [{ fixture: { status: { short: "2H", elapsed: 60 } } }];
  assert.equal(ttlSecondsFor("fixtures", live, undefined, {}), 300);
  assert.equal(ttlSecondsFor("fixtureDetail", live, undefined, {}), 300);
  assert.equal(ttlSecondsFor("events", live, undefined, {}), 300);
});

test("penalty shootouts and suspensions count as live for TTL purposes", () => {
  const shootout = [{ fixture: { status: { short: "P" } } }];
  assert.equal(classifyFixtureStatus(shootout), "live");
  const suspended = [{ fixture: { status: { short: "SUSP" } } }];
  assert.equal(classifyFixtureStatus(suspended), "live");
});

test("fixture detail classification still reads its single fixture", () => {
  const finished = [{ fixture: { status: { short: "FT" } } }];
  assert.equal(ttlSecondsFor("fixtureDetail", finished, undefined, {}), 24 * 3600);
  const upcoming = [{ fixture: { status: { short: "NS" } } }];
  assert.equal(ttlSecondsFor("fixtureDetail", upcoming, undefined, {}), DEFAULT_TTL_SECONDS.fixtureDetail);
});
