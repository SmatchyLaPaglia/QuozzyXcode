# STRUCTURE

## GC Auth Flow

```
CTBM() init (CodeaTurnBasedMatches.lua:~10)
  → self.localPlayer = objc.GKLocalPlayer.localPlayer
  → self._listener = self:_makeLocalPlayerListener()   ← GKLocalPlayerListener delegate
  → self.localPlayer:registerListener_(self._listener)
  → self:_authenticate()

CTBM:_authenticate() (line ~730)
  → if already authenticated: fire _uponDetectingAuthentication() immediately
  → else: set localPlayer.authenticateHandler = fn(vc, err)
      vc non-nil  → presentModalViewController_(vc)  [shows GC login UI]
      vc nil, err nil → _uponDetectingAuthentication()
      err non-nil → silent fail

_uponDetectingAuthentication set in Main.lua:~854
  → defineAvatarsAfterMicrodelay()
  → requestHomeScreenBadgePermission()
  → refreshHomeScreenBadgeFromGCMatches()
  → requestAutoOpenFinishedMatchCheck()

Re-triggering auth on demand: NOT POSSIBLE via re-assigning authenticateHandler
  → bridge does not call the handler on re-assignment after initial auth cycle
  → GameKit only re-calls authenticateHandler when auth state changes (e.g. user signs in via Settings)
  → solution: openGCSignInOverlay() — shows tap-to-dismiss overlay; user signs in via Settings then taps versus again
```

## Versus / Play Again Auth Gate (unauthenticated)

```
Both buttons check tbm.localPlayer.authenticated == true (exact boolean, not truthy)
  authenticated → proceed normally
  not authenticated → openGCSignInOverlay(pendingAction)

openGCSignInOverlay (OverlayPanels.lua)
  → sets gcSignInOverlay=true
  → draws tap-to-dismiss panel (title + body only, no button)
  → dismisses on any tap; user taps versus/playAgain again once signed in

touch routing: handleGCSignInOverlayTouch (Main.lua touched(), before state handlers)
  → any ENDED/CANCELLED touch dismisses
```

## Play Again Flow

```
NOTE (stale as of the replay-avatar button below, still kept for the rest of this section's
plumbing which is accurate): the main menu's section-4 button row now DOES show a 3rd
"play last opponent" button (menuHitRects.playAgain, HaikuMenu.lua ~line 726, hasReplay =
getLastMatchReplaySettings().opponentId) whenever a last-match opponent exists — opponent
avatar + win/loss record ("W - L", no circles, just numbers with a dash) on a rotated
rounded-rect button matching solo/vs. Tapping it is the "playAgain" key below, which still
routes through startLastMatchReplayFromMenu() exactly as this section describes.
  Vertical centering (2026-08-11 fix): the avatar (avatarBaseCY=0.20*btnH) and the win/loss
  row (badgesBaseY=-0.22*btnH) were independently hand-placed and, as a rigid group, sat
  visibly high in the button — more empty space below than above. groupYOffset now shifts
  both by the same amount, computed from their combined bounding box (avatar top edge to
  the win/loss row's bottom edge) so the pair is centered in btnH regardless of how the two
  base offsets or avatarSize/badgeR are tuned later.

Legacy flow (still functional via startLastMatchReplayFromMenu in Main.lua):
  → getLastMatchReplaySettings()
  → authenticated? no  → openGCSignInOverlay()
  → authenticated? yes → startLastMatchReplayFromMenu()  [Main.lua]

startLastMatchReplayFromMenu()
  → getLastMatchReplaySettings()  ← reads lastMatchReplaySettings cache or disk (LAST_MATCH_REPLAY_KEY)
  → settings nil/false → returns (no-op, no matchmaker)
  → beginReplayMatchmakingBusy("matching...")  ← sets replayMatchmakingBusy=true
      !! this blocks ALL touches in touched() until cleared !!
      !! if async callback never fires, both buttons dead until app restart !!
  → _tryRematchForLastReplay(settings)

_tryRematchForLastReplay(settings)  [Main.lua]
  → uses settings.opponentPlayerID (deprecated playerID format e.g. "G:12345")
    with GKPlayer:loadPlayersForIdentifiers_withCompletionHandler_
  → IMPORTANT: gamePlayerID ("A:_..." / "G:..." modern format) returns 0 results
    from loadPlayersForIdentifiers — must use the deprecated playerID field
  → on success: GKTurnBasedMatch:findMatchForRequest_withCompletionHandler_
      with request.recipients = {gkOpponent}
  → on match created: endReplayMatchmakingBusy() → tbm:_setCurrentMatch() → enterQMatch()
  → all error paths call _showGenericMatchmaker() which also calls endReplayMatchmakingBusy()

Where opponentPlayerID comes from:
  makeQMatchFromGK() [qMatch_qPlayer.lua] stores q.opponentPlayerID = pl.playerID
  persistLastMatchReplaySettingsFromQMatch() [Main.lua] saves it to disk payload
  Call sites: finalizeCompletedTurnBasedMatch() [GameCenter.lua] — unconditional ✓
              enterQMatch() [GameCenter.lua] — guarded: only fires when tbm match is already ended
              (guard prevents open rematch from overwriting ended match's saved ID)
```

## Versus Button Flow (2026-09-07 rewrite — matchmaker removed)

```
GKTurnBasedMatchmakerViewController is GONE — CTBM:showMatchmaker()/_makeMatchmakerDelegate()/
  onMatchmakerCancelled/onMatchmakerError all deleted (CodeaTurnBasedMatches.lua). The vs button
  now opens an app-drawn overlay (MatchSelection.lua) instead of any native GameKit UI.

HaikuMenu.lua: handleMenuTouch() key=="vs"  (section 4 button)
  → tbm exists?  no → openGCMatchmakerErrorOverlay()
  → authenticated? yes → openVsOverlay()
                   no  → openGCSignInOverlay()

openVsOverlay() [MatchSelection.lua]: vsOverlay=true, vsOverlayMode="list",
  refreshVsMatchesList("open"). drawVsOverlay()/handleVsOverlayTouch() wired into Main.lua's
  draw()/touched() at the same tier as recordsOverlay (before state-specific routing).

refreshVsMatchesList(reason): GKTurnBasedMatch:loadMatchesWithCompletionHandler_ → for each
  match, makeQMatchFromGK(m, decodedData) → classify:
    ended = tbm:_getEndStateFromMatch(m) ~= nil
    viewed = ended and vsMatchAlreadyViewed(q.id, oppId)   -- see below
    SKIP entirely if ended AND viewed (belongs in Records now, not this inbox)
    needsAction = (not ended and local hasn't played) or (ended and not viewed)
  Sorted newest-first into vsListEntries. vsHasActionable = true if ANY entry needsAction —
  this one flag drives the vs-button's red dot (Badges.lua drawVsButtonBadge, no number, just
  a static dot at the button's corner — replaces the old hopping "MATCH READY" badge, see
  "vs-button badge" section below).
  Triggered from: menu tap (openVsOverlay), tbm:uponDetectingAuthentication ("auth"),
  onReceivingTurn/onTurnEnded ("receivingTurn"/"turnEnded"), app foreground ("foreground").

"Already viewed" (vsMatchAlreadyViewed, MatchSelection.lua): NO separate viewed-flag store.
  A finished match counts as viewed exactly when its COMPLETE snapshot already exists in
  matchHistoryByOpponent[oppId] (recordMatchSnapshot, opponentRecords.lua) — which only
  happens when buildEndScreenModel() actually runs for it (EndScreenFP.lua), i.e. the user
  opened its end screen. So "tap a finished game in the vs list" → vsOpenMatchEntry() →
  enterQMatch() → end screen builds → capture hook fires → next refreshVsMatchesList() call
  naturally excludes it (already ended+viewed) and it shows up under Records instead. This
  IS the "disappears from list, added to Records only once viewed" behavior from the task
  spec — no new plumbing needed beyond reusing the existing capture hook.

Row tap → vsOpenMatchEntry(entry): tbm:_setCurrentMatch(entry.gkMatch) → makeQMatchFromGK →
  enterQMatch() — same shared entry point every other flow uses (turn receipt, Play Again,
  new game). "+ New Game" row → vsOpenFriendPicker() (mode="friends").

Friend picker (mode="friends"): vsLoadFriends() calls
  tbm.localPlayer:loadFriendPlayersWithCompletionHandler_ (GKLocalPlayer, iOS 14.5+; first
  call triggers the system friend-list permission prompt — Info.plist
  NSGKFriendListUsageDescription). Deliberately NO automatch — recipients list is always
  exactly one chosen GKPlayer. Row tap → vsStartNewMatchWithFriend(friendEntry): builds a
  GKMatchRequest with recipients={chosenPlayer}, GKTurnBasedMatch:findMatchForRequest_
  withCompletionHandler_ (same proven pattern as _tryRematchForLastReplay/"Play Again",
  Main.lua) → on success, same tbm:_setCurrentMatch → makeQMatchFromGK → enterQMatch chain.
  "Manage Game Center Friends" button → vsOpenNativeGameCenterFriends(): presents
  GKGameCenterViewController(viewState=.localPlayerFriendsList) — there is no API for a
  third-party app to send a friend request programmatically, so this just deep-links to
  Apple's own Game Center friends screen (closest available equivalent).

Old auto-open-on-launch mechanic REMOVED (requestAutoOpenFinishedMatchCheck/
  maybeAutoOpenMostRecentFinishedMatch/finishedMatchAutoCheckPendingReason/
  LAST_VIEWED_FINISHED_MATCH_ID_KEY, all Main.lua) — the vs list is now the only way a
  finished match's end screen gets opened; nothing auto-opens on launch anymore.

NOT verified with real taps: this environment has no touch-injection tool, and synthetic
  touched({state=BEGAN/ENDED,...}) calls invoked from inside a temporary draw()-tail QA hook
  did not visibly reach handleMenuTouch during this session (no devLog output at all from
  that hook, despite drawVsButtonBadge — reading the exact same menuHitRects.vs at the same
  point in the same frame — visibly rendering correctly in a screenshot). Root cause not
  isolated (possibly a Codea/Xcode-runtime Lua-source caching quirk across repeated
  simctl install cycles without a version bump; possibly something else). What IS verified
  live: refreshVsMatchesList against real Game Center data (confirmed via devLog against two
  real accounts' actual match history, "count=9 actionable=true" etc.), and the vs-button red
  badge rendering correctly in a screenshot. The overlay's own open/friend-picker/row-tap
  interaction needs a real on-device tap-test pass.
```

## vs-button badge (Badges.lua, 2026-09-07 — replaces the old floating badge)

```
Old system (DELETED): matchBadge table + pickMatchBadgePosition/activateMatchBadge/
  deactivateMatchBadge/updateMatchBadge/drawMatchBadge/handleMatchBadgeTouch — a red circle
  with "MATCH READY / TAP HERE" text that hopped to a new random position every few seconds,
  with its OWN independent GK polling loop (refreshPendingMatchesForBadge, 8s timer).

New system: drawVsButtonBadge(rect) — a small static red dot (no number, no animation, no
  independent polling) at the top-right corner of menuHitRects.vs, shown purely from
  vsHasActionable (MatchSelection.lua's refreshVsMatchesList — see above). One flag, one
  source of truth, no separate GK loading path to keep in sync with the vs list itself.
  badgeSuppressed() (renamed from matchBadgeSuppressed, same purpose) still guards against
  drawing under any other overlay, now including vsOverlay itself.
  pendingTurnMatches / storePendingTurnMatch / removePendingMatchById / clearPendingMatches
  kept as a legacy no-op-ish store — ONLY consumer left is the debug "Simulate Incoming Turn"
  parameter action (qMatch_qPlayer.lua), repointed to nudge refreshVsMatchesList so that
  debug hook still does something visible under the new system.
```

## Quick Start (Badges.lua, 2026-09-08 — the action half of the old floating badge)

```
The original hopping "MATCH READY / TAP HERE" badge was actually two things fused together:
a passive signal (something needs you) and a fast-path action (tap to jump straight into it
without opening any list). The 2026-09-07 rewrite above kept only the signal half (the static
vs-button dot). This restores the action half as its own component, same hop/ripple mechanic
as before, clearer label ("QUICK START\nNEXT MATCH"), retargeted to the new data source.

quickStart table / _pickQuickStartPosition / _activateQuickStart / _deactivateQuickStart:
  same hop-to-a-new-random-spot-every-few-seconds + ripple-ring visual as the old matchBadge,
  same avoid-rect (menu button block) and min-hop-distance logic, copied over unchanged.
updateQuickStart(dt) [Main.lua draw(), same tier as updateConfetti]: STATE_MENU only;
  refreshes vsListEntries on menu-entry and every quickStartPollInterval=8s while sitting on
  the menu (belt-and-suspenders freshness on top of the auth/turn/foreground triggers already
  in MatchSelection.lua); activates/deactivates purely off vsHasActionable.
vsQuickStartBestEntry(): newest entry in vsListEntries with needsAction==true (same list,
  same sort, just picks the first instead of showing them all).
handleQuickStartTouch(t) [Main.lua touched(), first dibs on STATE_MENU — same tier the old
  handleMatchBadgeTouch had]: circular hit-test against quickStart.x/y/radius; tap →
  vsOpenMatchEntry(vsQuickStartBestEntry()) — the SAME function the vs list's own row-tap
  uses, so quick-start and "tap the row yourself" are one code path, not two.
Verified visually (screenshot, live Game Center data): renders correctly, ripple animation
  intact, label reads "QUICK START / NEXT MATCH", coexists with the vs-button dot badge.
  Not re-tuned: the avoid-rect (avoidOrigin/avoidW/avoidH) is copied verbatim from the old
  matchBadge and was tuned for the pre-vs-overhaul button layout — in one observed hop it
  landed close enough to the "re" button to visually overlap it. Same characteristic the old
  badge had; if it's worth tightening, the avoid rect is the first place to look.
2026-10-10: plates are NOT avoided (free rein, by request); hops must land >=40% of the shorter
  screen side from the previous spot (falls back to farthest candidate); badge text
  tilt restored (rotate(qs.rotation), +-rotationDegRange re-rolled per hop).
```

## Turn Receipt Flow

```
GKLocalPlayerListener.player_receivedTurnEventForMatch_didBecomeActive_
  → thisCTBM:_onReceivingTurn(o__match, dataTable)

Main.lua tbm:onReceivingTurn callback (~862)
  → makeQMatchFromGK(gkMatch, dataTable)  [qMatch_qPlayer.lua]
  → enterQMatch(q)  [GameCenter.lua]
```

## Simultaneous Play — initial handshake (2026-09-02)

```
GOAL: decouple "playing your round" from GameKit's turn alternation. Old model: P1 plays
  fully, THEN ends their GK turn (the only point board/score are ever sent), THEN P2 can
  start. New model: as soon as a match is created, the board is relayed immediately via an
  auto turn-end carrying no score — both players can then play whenever they want.

enterQMatch(q) [GameCenter.lua ~238]:
  1. FIRST CHECK (before anything else): if currentQMatch.id==q.id and state is
     STATE_READY/STATE_PLAY and I haven't submitted (didPlay==false), this is an incoming
     turn-event for a match I'm ACTIVELY PLAYING LOCALLY — merge only the opponent's
     q.players[oppId] slot into currentQMatch and return, WITHOUT calling
     startRoundFromCurrentSettings() (which would otherwise unconditionally reset
     score/foundWords/timeRemaining and regenerate the board — see qMatch_qPlayer.lua:115).
     Under the old strictly-sequential model this collision could never happen (you could
     only start a round when it was already your GK turn); under simultaneous play it's
     routine — P2's turn-pass can land while P1 is still mid-round on the same match.
  2. needsInitialHandshake flag: computed right after ensureQMatchPlayers — true when
     tbm.isMyTurn==true AND the incoming q.boardTiles fails areBoardTilesValidForSize(),
     AND no player in q.players has didPlay==true. "No valid boardTiles in the incoming
     payload" reliably means nothing has ever been sent for this match (makeQMatchFromGK
     only ever sets q.boardTiles from decoded GK data — qMatch_qPlayer.lua:277) — i.e. this
     is the creator's very first turn-event right after match creation (including "Play
     Again" rematches, Main.lua:415 / qMatch_qPlayer.lua's _tryRematchForLastReplay path —
     same shape as a fresh matchmaker match).
  3. NOTE: the pre-existing fallthrough (isMyTurn==false && didPlay==false → proceeds to
     startRoundFromCurrentSettings() rather than forcing the end/waiting screen,
     GameCenter.lua ~348-369) already supported "start playing even when it's not my GK
     turn" — no gating change was needed there. Only the two things above (#1, #2) were
     actually missing.
  4. At the very end: startRoundFromCurrentSettings() (unchanged) then, if
     needsInitialHandshake, beginInitialHandshakeSend(currentQMatch).

SUPERSEDED (2026-09-24 merge): attemptHandshakeSend no longer exists. The handshake is now
  just one "leg" of the generalized relay — see "Turn-send relay" below. Original notes kept
  for history:
beginInitialHandshakeSend(q) / attemptHandshakeSend(matchId) [GameCenter.lua]:
  sets awaitingHandshakeSend=true, builds turnData (boardSize/minWordLen/boardTiles/players
  — same shape as submitFinalCommentFromEndScreen's, no score/didPlay), stores it in
  pendingTurnSendsByMatchId[q.id] (persisted via persistPendingTurnSends — this table +
  persist/load fns already existed unused in qMatch_qPlayer.lua:1-13, now wired up), calls
  tbm:endTurnWithDataTable(turnData, onError).
  RETRY: up to HANDSHAKE_MAX_ATTEMPTS=3, backoff HANDSHAKE_RETRY_DELAYS via tween.delay
  (same idiom as Avatars.lua:230). After 3 failures: clear awaitingHandshakeSend (let the
  player through to play) but leave the pending entry on disk for background retry.
  CTBM:endTurnWithDataTable(t, onError) [CodeaTurnBasedMatches.lua:806] gained the optional
  onError param — previously a failed turn-end was only logged, with no way for a Lua
  caller to observe it. Backward-compatible (existing call site passes nothing).

awaitingHandshakeSend (global bool, Main.lua): gates a NEW drawReadyMessage() branch
  [Board.lua ~538, "Sending board to <opponentAlias>..."] shown INSTEAD of the normal
  "tap to begin" panel, and blocks all touches in touched()'s STATE_READY branch
  [Main.lua ~1493] including the quit button (which would otherwise call endGameRound()
  and wrongly mark didPlay=true with score 0 mid-send). Cleared by the success path
  (tbm:onTurnEnded, Main.lua ~1068 — matches pendingTurnSendsByMatchId by matchID) or by
  retry exhaustion.

Background/cross-launch retry: pendingHandshakeResendReason deferred-flag, mirrors the
  existing finishedMatchAutoCheckPendingReason pattern exactly (Main.lua) — set on auth
  (tbm:uponDetectingAuthentication), on app-foreground transition, and once in setup();
  consumed in draw() → retryPendingHandshakeSends(reason) [Main.lua, near
  maybeAutoOpenMostRecentFinishedMatch — uses the same _safeObjCString/_safeArrayCount/
  _safeArrayGet + objc.async + pcall safety wrappers, NOT raw ipairs/== on ObjC objects,
  which don't reliably compare via the bridge]. Re-verifies tbm.isMyTurn==true (via
  tbm:_setCurrentMatch on the freshly-loaded GKTurnBasedMatch) before resending — never
  blindly resends without re-confirming turn ownership.

Reconciliation (verified unchanged, no code needed): submitFinalCommentFromEndScreen /
  finalizeCompletedTurnBasedMatch already branch purely on info.opponentPlayed +
  tbm.isMyTurn, never on chronological play order — works correctly regardless of which
  player plays first under the new model.
```

## Turn-send relay — all outgoing turns (GameCenter.lua + qMatch_qPlayer.lua, merged 2026-09-24)

> **Diverges from the agreed design** — code bundles score+comment into one send and only
> self-enforces the comment timeout. Spec: `MULTIPLAYER_DESIGN.md` ("Current code vs. this design").

```
One path for every outgoing turn. Replaces the separate handshake send + inline comment/
finalize sends.
computeNextOwedLeg(q, myId, now) [qMatch_qPlayer.lua]: pure. Returns "handshake"
  (q.needsInitialHandshake) | "result" | "finalize" | nil — what I owe this match right now.
attemptLegSend(q) [GameCenter.lua]: the ONLY entry point; safe to call speculatively (enterQMatch
  calls it every time). Freezes the payload into pendingTurnSendsByMatchId[id] =
  {leg, turnData, attempts} so retries resend identical bytes; a new leg replaces an older
  pending entry. handshake + result legs both attach recordSync (result=nil).
  beginInitialHandshakeSend(q) = set needsInitialHandshake + attemptLegSend.
attemptPendingLegSend(matchId): the actual send + retry (HANDSHAKE_MAX_ATTEMPTS).
onLegSendSucceeded(matchId): called from tbm:onTurnEnded (Main.lua). Clears the pending entry
  for ANY leg, clears needsInitialHandshake/awaitingHandshakeSend (handshake) or sets
  me.resultSent (result/finalize).
Comment timeout: finishedAwaitingDecisionByMatchId (persisted, load/persistFinishedAwaitingDecision)
  + checkFinishedMatchesForCommentTimeout(now) / applyCommentTimeoutIfExpired — swept by
  retryPendingHandshakeSends (Main.lua) on auth/foreground/setup, which then sends via
  attemptPendingLegSend or attemptLegSend.
decideComment(text): locks in a comment decision, then attemptLegSend.
Tests: lua tests/run_tests.lua (loads the real qMatch_qPlayer/GameCenter/opponentRecords
  source into a stub env). Manual two-device plan: MULTIPLAYER_TEST_PLAN.md.
```

## Match-story badges — "game ended" / "opponent commented" (merged 2026-09-24)

```
endedMatchBadgeIds / commentMatchBadgeIds (globals, declared in MatchSelection.lua): sets keyed
  by match id. Populated by refreshVsMatchesList from the SAME GameKit load that builds the vs
  list — no second poll. Built from EVERY decoded match, not just vsListEntries (an
  already-viewed finished match can still get a new comment). Logic is pure, in
  opponentRecords.lua: computeMatchBadges(liveMatches) → matchNeedsEndedBadge(bothPlayed,
  entry) / matchNeedsCommentBadge(oppComment, entry) (compares comment TEXT against
  matchHistoryByOpponent). Cleared per match when its snapshot is recorded. Drawn as dots in
  RecordsUI.lua (_drawMatchStoryBadgeDots, _opponentHasMatchStoryBadge).
```

## Simultaneous Play — creator lockout bug fix (2026-09-07)

```
SYMPTOM: the match creator (P1, holds isMyTurn==true at match creation, so
  needsInitialHandshake fires) could generate their board fine but then appeared unable
  to actually start playing — stuck on the "Sending board to <opponent>..." READY-screen
  message. The receiver (P2, gets a real board via the handshake, needsInitialHandshake
  computes false for them) never hit this — matches the "works for receiving player, not
  sending player" report.

ROOT CAUSE: Main.lua touched(), STATE_READY branch had
  `if awaitingHandshakeSend then return end` BEFORE the tap-to-start / quit checks —
  blocking ALL touches (not just a resend-in-flight indicator) until the outbound
  handshake turn-end confirmed success with GameKit. But the board is already generated
  locally by startRoundFromCurrentSettings() *before* beginInitialHandshakeSend() even
  fires (enterQMatch, GameCenter.lua) — nothing about playing your own round depends on
  the opponent having received it yet. The gate's original intent (per its own comment)
  was narrower: stop the quit button from firing endGameRound() with score 0 while a send
  was in flight — but quit-with-0 mid-send is actually the CORRECT quit semantics (see
  CLAUDE.md task note: quit ends the match as if time ran out), not a bug to guard
  against. The blanket `return` swept up the legitimate tap-to-start gesture too, which
  defeated the entire point of the handshake feature for whoever created the match.

FIX: removed the gate. STATE_READY now always allows quit and tap-to-start immediately;
  attemptHandshakeSend's existing retry loop (HANDSHAKE_MAX_ATTEMPTS=3, background retry
  via retryPendingHandshakeSends) keeps sending the board independently of what state the
  local player has moved on to. awaitingHandshakeSend / the "Sending board to..." message
  are now purely cosmetic — never gate input — and drawReadyMessage() is simply not shown
  once the player leaves STATE_READY, so there's nothing left to display once they've
  moved on.

NEW EDGE CASE covered: a fast player could now finish their entire round (and try to pass
  their turn / finalize via submitFinalCommentFromEndScreen or
  finalizeCompletedTurnBasedMatch, GameCenter.lua) before the handshake's own
  endTurnWithDataTable call has completed — two outbound endTurn calls for the same match
  racing. SUPERSEDED at merge into main (2026-09-24): the laptop-work helper
  clearPendingHandshakeForMatch was dropped. On main, every send goes through
  attemptLegSend -> pendingTurnSendsByMatchId[matchId] = {leg=...}, so a newer leg
  replaces the queued handshake entry, and onLegSendSucceeded clears it on any
  successful send. No stale background retry of the handshake payload can fire.
  Still does NOT cancel an already-in-flight network call (not possible via this API) — that
  remaining sliver (handshake send and real-result send both already dispatched to
  GameKit concurrently) is unverified live; flagged in HANDOFF.md for an on-device check
  with two real accounts.

NOT verified with real two-device taps (this environment has no touch-injection tool —
  same limitation noted throughout this doc's mockup sections). Verified via static trace
  of every call site of awaitingHandshakeSend, isMyTurn, and tbm.currentMatch. Needs a
  live pass: create a match from one account, confirm the creator can tap-to-start the
  instant the READY screen appears (before the "Sending board to..." message would have
  even had time to resolve), and separately confirm the handshake still actually reaches
  the opponent (their board should stop showing "?" / stop being invalid) even though nothing
  blocks the creator's own screen anymore.
```

## State Machine

```
States: STATE_MENU, STATE_READY, STATE_PLAY, STATE_END  (Main.lua constants)

STATE_END → STATE_MENU: NOT immediate
  startSeasonTransition() begins 0.7s color animation
  state = STATE_MENU set inside updateSeasonTransition() only after fade completes
  → draw() keeps calling drawEndScreenFP() for 0.7s after dismiss
  → guard ObjC teardown with boolean flags (not nil checks)
```

## Records UI — 3-level drill-down (RecordsUI.lua + opponentRecords.lua, 2026-08-09)

```
Menu records button -> opponents list -> that opponent's matches -> that match's end screen.
All Codea-drawn; the deepest level reuses the real end screen.

PERSISTENCE (opponentRecords.lua): matchHistoryByOpponent[oppId] = { <snapshot>, ... }
newest-first, saved as JSON under saveLocalData key "MatchHistoryV1", capped 50/opp.
opponentRecords (aggregate W/L) is SEPARATE and unchanged. Snapshot fields:
  { id, endedAt, boardSize, minWordLen, boardTiles, oppId, oppAlias, complete, outcome,
    localScore, oppScore, localWords, oppWords, localComment, oppComment }.
  Scores are the RESOLVED/counted scores; localWords/oppWords are the RAW per-player found
  words (so a re-view reconstructs the same reconciled columns the original showed, and the
  match-list row can show both counted score and raw "words found" count).
recordMatchSnapshot(m): upsert by id — replaces only when the incoming is at least as
  complete and as recent (a completed version wins over an earlier in-progress one), and
  ONLY writes to disk when content actually changed (it runs every frame the end screen is
  up; a content signature gates the write). matchesForOpponent(oppId) reads the list.
HISTORY IS FORWARD-ONLY: nothing was captured before this shipped, so pre-existing matches
  can't appear (their board/word/comment data was never stored). Aggregate W/L is unaffected.

CAPTURE HOOK (EndScreenFP.lua buildEndScreenModel, after reconcile): whenever a full match
  record is on the device AND the local player has played it (complete OR in-progress —
  gate is `assignedOpponent and pLocal.didPlay`), builds a snapshot and calls
  recordMatchSnapshot. This is the single capture point; it fires for a fresh finish, an
  opponent-finished match opened from Game Center, and an initiator examining their own
  in-progress game before the opponent moves (recorded incomplete, upserted to complete when
  the finished version is later viewed). Re-viewing history re-hits it but dedups to a no-op.

UI (RecordsUI.lua): recordsOverlayMode "grid" (opponents) | "detail" (matches). Shared wide
  panel (WIDTH-16 × HEIGHT*0.9, drawn via drawRoundedRect — NOT the smaller prebuilt
  overlayPanelRecords sprite anymore). Every row is an outline-only rounded-rect card
  (_drawRowCard: two concentric fills — border color, then panel color inside — since
  drawRoundedRect has no thin-stroke mode; border = tileText @ ~70 alpha).
  drawRecordsOpponentsList: avatar left, then two stacked lines — name (larger) on top,
  stats "total games: N, games won: N (N%)" below (NO red circles anymore — removed
  _drawLargeScoreBadges usage; the function still exists but is unused).
  drawRecordsMatchesList: full-row-height board thumbnail (getRecordsBoardThumb) on the left,
  then three stacked rows — opponent comment balloon, local comment balloon (both via
  _drawMiniBalloon, now wider and with a tailSide arg: opp="left", local="right"), and a
  bottom line of `mm/dd/yyyy  <result>` where result is "you won N to N" / "you lost N to N" /
  "you tied N-N" / "in progress" (no scores/word-counts/opponent-name line — deliberately
  minimal). handleRecordsTouch is tap-vs-drag aware (movement > _RECORDS_TAP_SLOP = scroll,
  else a row tap drills down); bottom button is "Close" in grid, "Back" in detail — sized
  listWidth x 60 (2026-08-11, was a fixed 200x48 pill) to match the end screen's own
  bottom button (EndScreen.lua buttonH=60, full contentW) for visual consistency between
  the two overlays; both records levels share this one drawButton call.
  Badge suppression: matchBadgeSuppressed() (Badges.lua, global) is a shared predicate —
  colorInspectorOverlay/showInfoOverlay/recordsOverlay/balloonMockupOverlay/
  balloonColorPickerOverlay/gcSignInOverlay/gcMatchmakerErrorOverlay/genericAlertActive —
  used by BOTH drawMatchBadge (visibility) and handleMatchBadgeTouch (hit-testing). Bug
  fixed 2026-08-11: handleMatchBadgeTouch used to only check `recordsOverlay`, so while any
  OTHER overlay was open, a tap landing on the badge's floating (arbitrary) position could
  still open a match even though the badge was never drawn that frame — reported as "a
  match started while I was closing an overlay." Now both read the same predicate so they
  can't drift apart again.
LEVEL 3 (openHistoricalMatchEndScreen): saves live game state into recordsSavedLiveState,
  reconstructs currentQMatch from the snapshot (opponent didPlay mirrors completeness;
  recordOutcomeApplied=true so the end screen doesn't re-count W/L), sets score/foundWords/
  etc, sets endScreenReturnToRecords={oppId}, closes the overlay, state=STATE_END. The end
  screen renders unchanged AT ITS NORMAL SIZE; composer stays hidden (no live
  tbm.currentMatch). When endScreenReturnToRecords is set the end screen's play-again button
  is replaced by a "Back" button (EndScreenFP.lua ~1682) whose action is
  disposeEndScreenAndReturnToMenu — i.e. it duplicates the × (a rematch offer doesn't belong
  in a history view).
RETURN PATH: disposeEndScreenAndReturnToMenu (EndScreen.lua) intercepts — if
  endScreenReturnToRecords is set and pendingRematchAfterEndScreenExit is NOT (rematch goes
  to menu instead), it reopenRecordsInDetailMode(oppId) + restoreLiveStateAfterHistoricalView()
  + state=STATE_MENU, landing back on the match list with live state restored.

TWO GOTCHAS fixed here (both easy to reintroduce):
  - RENDER-TO-TEXTURE UNDER CLIP: getRecordsBoardThumb / unknownPlayerAvatar use setContext,
    which produces GPU garbage if called while a clip() scissor is active. Both lists
    PRE-GENERATE all thumbnails/avatars BEFORE clip() (cached), then the clipped loop is a
    pure draw; drawAvatarCircle is passed a non-nil image so it never creates one in-clip.
    Because unknownAvatarImageCache is keyed by size|color, ONE in-clip render poisons that
    size app-wide (vs friends list 56px == Records 56px). MatchSelection.lua vs game/friends
    lists regressed this in the laptop-work merge; fixed 2026-09-26 with the same
    pre-generate-before-clip pattern (entryAvatars/entryThumbs, friendAvatars).
  - ALL-BLACK AVATARS (2026-09-26): NOT the clip issue and NOT the CircleS shader.
    readImage() inside an objc.async / GameKit callback returns a BLANK image (right size,
    zero pixels — verified on device via DevRemote, same main thread as draw()). The vs list
    refresh (and makeQMatchFromGK → ensureAvatarForOpponent) called getOpponentRecordAvatar
    from those callbacks, cached the blank image in OpponentRecordAvatarCache → black circles.
    Fix: Main.lua sets CODEA_RENDER_PASS only during draw()/touched() (real bodies are now
    drawFrame()/touchedFrame()); getOpponentRecordAvatar returns nil (uncached) outside it,
    and _drawVsMatchesList resolves e.avatar pre-clip. This was a violation of the existing
    "NEVER call UIKit/Codea from inside an objc callback" rule (ObjC bridge section) —
    readImage counts, and it fails SILENTLY (blank image) rather than crashing.
  - UTF-8 TRUNCATION: _truncateWithEllipsis must not cut mid-multibyte-char (an em dash split
    across the cut = invalid UTF-8 that textSize mis-measures and text() renders as nothing —
    it silently ate the in-progress row's "waiting" line). It now backs the cut off any
    trailing UTF-8 continuation byte.
```

## Ready-Screen Dice Rattle (Board.lua, 2026-08-08)

```
STATE_READY previously showed static "?" on every tile. Now shows randomly-changing
letters (readyRattleLetters[r][c], readyRattleNextFlip[r][c] — Board.lua, right before
generateBoardTiles()), like dice being shaken, updated by updateReadyRattle() which
Main.lua's draw() calls once/frame during STATE_READY (before drawBoard()).
Per-tile independent stagger: each cell flips to a new randomDiceLetter() at its own
ElapsedTime-based next-flip time (~0.12-0.30s apart), not synchronized — reads as a
rattle, not a synchronized blink.
DELIBERATELY disconnected from `board`: `board` (the real tiles) is generated by
generateBoard() inside startRoundFromCurrentSettings(), BEFORE state is even set to
STATE_READY. The rattle table is a separate global fed by randomDiceLetter(boardSize),
which just pulls a random face off a random die from DICE_4x4/5x5/6x6 — there is no
code path connecting what's showing at the moment of tap to the tiles STATE_PLAY reveals.
drawBoard()'s STATE_READY branch reads readyRattleLetters instead of board; the
STATE_PLAY branch (and everywhere else) is untouched, still reads board[r][c] directly.

Positional jitter (2026-08-09, drawBoard()'s tile-drawing loop): each STATE_READY tile also
wobbles a few % of tileSize around its resting spot — jx/jy computed per-tile from
sin/cos(ElapsedTime * freq + r*k1 + c*k2), phase seeded from (r,c) so neighbors don't move
in sync. Added to BOTH the tile's drawRoundedRect call and its text() call so the letter
stays glued to the tile. Purely cosmetic, drawn on top of the (also cosmetic) letter-flip —
neither touches tileRects (hit-testing/tap targets are unaffected).

Rotation tilt (2026-08-09, same loop): each tile also rotates ±7° on its own sin() phase
(different freq/phase multipliers than the position wobble, so they don't lock into one
simple back-and-forth). Rotation requires pushMatrix()/translate(x+jx,y+jy)/rotate(angle)/
popMatrix() with the tile drawn at LOCAL (0,0) inside that block — drawRoundedRect/text
take absolute coords normally, so this is a separate code path from the angle==0 case
(STATE_PLAY, or any tile that happens to roll a zero angle) which still draws directly at
(x+jx, y+jy) with no matrix push, cheaper for the common case.

Snap-in on tap (2026-08-09): the jitter formula was factored out into
computeReadyTileJitter(r,c,w) so it can be reused OUTSIDE drawBoard() too.
captureBoardSnapAnim() (called from Main.lua touched(), the READY-tap-to-start handler,
BEFORE state flips to STATE_PLAY) snapshots every tile's CURRENT jx/jy/angle into
boardSnapAnim.tiles. drawBoard()'s STATE_PLAY branch then eases that snapshot back to
(0,0,0) over boardSnapAnim.duration (0.16s, quadratic ease-out) instead of the tiles
just popping straight to their resting position — so gameplay starts with the dice
visibly settling FROM wherever they were rattling, not a hard cut. boardSnapAnim.active
self-clears at the top of drawBoard() once elapsed >= duration; nothing else needs to
poll or reset it. Same "draw-time offset only" property as the jitter itself — tileRects
(hit-testing) never see this, only the visual draw position/rotation.
```

## Info / About Overlay (OverlayPanels.lua, 2026-08-09)

```
Rewrote drawInfoOverlay() from a tiny centered popup (just the haiku attribution — now
redundant with HaikuMenu's own attribution line beneath the haiku) into a near-fullscreen
(WIDTH-32 x HEIGHT-110), scrollable About panel. Manual scroll (infoScrollY/
infoScrollTouchId/infoScrollPrevY + infoOverlayGeom), same hand-rolled pattern as
RecordsUI.lua's recordsScrollY (not the ScrollList class, which assumes uniform row
height — wrong fit for headers/paragraphs/bullets of different sizes).

ABOUT_CONTENT: array of {type="h1"|"p"|"bullet", text=, lead=} blocks — the actual copy.
buildAboutLines(wrapWidth) flattens it into display lines (word-wrapped via local
wrapTextLines()), cached in aboutLinesCache keyed by wrapWidth so it isn't rebuilt every
frame. Bullets render as a bold lead-in line ("• Lead:") followed by an indented normal
paragraph — Codea's text() can't mix bold/regular within one string, so inline markdown
bold is split into two lines instead of attempted as rich text.

SCROLL MATH GOTCHA (caught only by forcing infoScrollY=900 + a devLog dump before
shipping, NOT by the unscrolled screenshot which looked fine): cursorY must be
`bodyTop + infoScrollY`, not `bodyTop - infoScrollY`. With minus, any infoScrollY > 0
pushes every line below bodyBottom and the panel renders completely blank (the walk
never recovers since it only ever subtracts line heights going forward). The drag
handler mirrors this: dragging up (dy = t.y - prevY > 0) must ADD to infoScrollY, not
subtract. If touching this again, sanity-check with a forced non-zero infoScrollY +
devLog(totalH, bodyHeight, maxScroll) — the bug is invisible at infoScrollY=0.

openInfoOverlay()/closeInfoOverlay() reset scroll state; HaikuMenu's key=="info" calls
openInfoOverlay() (not showInfoOverlay=true directly, so scroll always starts at 0).
handleInfoOverlayTouch() wired into Main.lua touched() same tier as handleRecordsTouch().

drawMatchBadge() (Badges.lua) gated on `if showInfoOverlay then return end`, matching its
existing colorInspectorOverlay guard — needed once the panel went near-fullscreen (the old
tiny popup never overlapped the badge's screen position, so this was never an issue before).
NOTE: an iOS/GameKit system banner ("Welcome back <player>", the native Game Center
auth toast) can ALSO render on top of everything, including this panel, on a fresh
launch/re-auth — that one is OS chrome, not app-drawn, and not fixable from Lua; it clears
on its own after a few seconds and isn't a bug.
```

## ObjC UITextField Lifecycle (end screen comment field)

```
EndScreenFP.lua: ensureEndScreenNativeCommentField()
  → creates objc.UITextField, addSubview_
  → guarded by endScreenCommentFieldTornDown flag

teardownEndScreenCommentField()
  → resignFirstResponder_(), removeFromSuperview_()
  → sets endScreenCommentFieldTornDown = true
  → removes NSNotificationCenter KB observers

endScreenCommentFieldTornDown reset: syncEndScreenCommentState() on new match ID
```

## Comment Phase Gate

```
currentFinalCommentPhase()  [GameCenter.lua:~104]
  guard1: useTurnBased && q && q.players && tbm && tbm.currentMatch
  guard2: pid && me && me.didPlay   ← does NOT require opponent slot
  returns: { localCanCompose=(tbm.isMyTurn), opponentPlayed=(oppData~=nil && oppData.didPlay) }

shouldShowFinalCommentComposer() → info and info.localCanCompose

Initiator missing-field bug root: firstNonLocalParticipant() returns nil when
  opponent.remoteStatus="matching" (no .player object yet) → no oppData slot → guard2 failed
  Fix: guard2 no longer requires oppId/oppData
```

## Key File → Function Index

| concern | file | function |
|---|---|---|
| menu draw (6-section layout) | HaikuMenu.lua | drawMenu() |
| versus tap (section 4) | HaikuMenu.lua | handleMenuTouch() key=="vs" |
| solo tap (section 4) | HaikuMenu.lua | handleMenuTouch() key=="solo" |
| board size cycle (section 2) | HaikuMenu.lua | handleMenuTouch() key=="boardSize" |
| min word len cycle (section 3) | HaikuMenu.lua | handleMenuTouch() key=="minWordLen" |
| records tap (section 5) | HaikuMenu.lua | handleMenuTouch() key=="records" |
| info tap (section 5) | HaikuMenu.lua | handleMenuTouch() key=="info" |
| robot tap (section 4) | HaikuMenu.lua | handleMenuTouch() key=="robot" |
| GC auth | CodeaTurnBasedMatches.lua | CTBM:_authenticate() |
| unauthenticated gate | OverlayPanels.lua | openGCSignInOverlay(), drawGCSignInOverlay(), handleGCSignInOverlayTouch() |
| post-auth setup | Main.lua ~854 | tbm:uponDetectingAuthentication callback |
| vs button / matches inbox UI | MatchSelection.lua | openVsOverlay(), drawVsOverlay(), handleVsOverlayTouch(), refreshVsMatchesList() |
| new game (friend picker) | MatchSelection.lua | vsOpenFriendPicker(), vsLoadFriends(), vsStartNewMatchWithFriend() |
| native GC friends deep-link | MatchSelection.lua | vsOpenNativeGameCenterFriends() |
| vs-button red badge | Badges.lua | drawVsButtonBadge() |
| turn receipt | CodeaTurnBasedMatches.lua | _makeLocalPlayerListener() |
| qMatch build | qMatch_qPlayer.lua | makeQMatchFromGK() |
| enter match | GameCenter.lua | enterQMatch() |
| end game | GameCenter.lua | endGameRound() |
| comment gate | GameCenter.lua | currentFinalCommentPhase() |
| comment submit | GameCenter.lua | submitFinalCommentFromEndScreen() |
| finalize match | GameCenter.lua | finalizeCompletedTurnBasedMatch() |
| outgoing turn relay (all legs) | GameCenter.lua | attemptLegSend(), attemptPendingLegSend(), onLegSendSucceeded() |
| which leg is owed | qMatch_qPlayer.lua | computeNextOwedLeg() |
| comment timeout | qMatch_qPlayer.lua | checkFinishedMatchesForCommentTimeout(), applyCommentTimeoutIfExpired() |
| match-story badges | MatchSelection.lua + opponentRecords.lua | refreshVsMatchesList() → computeMatchBadges() |
| initial handshake send | GameCenter.lua | beginInitialHandshakeSend() → attemptLegSend() |
| handshake wait UI | Board.lua | drawReadyMessage() awaitingHandshakeSend branch |
| handshake background retry | Main.lua | retryPendingHandshakeSends(), requestPendingHandshakeResendCheck() |
| comment field ObjC | EndScreenFP.lua | ensureEndScreenNativeCommentField(), teardownEndScreenCommentField() |
| end screen draw | EndScreenFP.lua | drawEndScreenFP() → buildEndScreenModel() → drawEndScreenWith() |
| end screen touch | EndScreen.lua | handleEndScreenTouch() |
| avatars | Avatars.lua | loadLocalPlayerAvatar() |
| generic alert | HaikuMenu.lua | showGenericAlert(), drawGenericAlert(), dismissGenericAlert() |
| play-again tap (section 4) | HaikuMenu.lua | handleMenuTouch() key=="playAgain" |
| debug dialog tap | HaikuMenu.lua | handleMenuTouch() key=="debugDialog" |
| logging system | Main.lua ~49 | devLog(), print = devLog, ring buffer, _flushLogBuffer() |
| file I/O diagnostic | Main.lua ~862 | testTextSaves(), testImageSaves(), resetTestState() |
| platform gotchas | XCODE_CODEA.md | File I/O reference, path behavior matrix |

## ObjC Bridge: Key Patterns

- devLog() → objc.log() → Xcode console (🧑‍💻 prefix) ← USE THIS for debugging
- print() → Codea internal log only, NOT visible in Xcode
- CTBM:_major() → calls devLog() when available ← also visible in Xcode console
- CTBM:log() → uses print() ← NOT visible in Xcode
- ObjC method colons → underscores; trailing colon → trailing underscore: `openURL:options:completionHandler:` → `openURL_options_completionHandler_`
- Callback parameter names MUST have type prefix: b=bool, o=object, s=string, i=int, f=float
  e.g. `function(bSuccess)` not `function(success)` — unprefixed params receive nil
- NEVER call UIKit/Codea (or anything that touches Codea's draw cycle) from inside an objc
  callback/delegate — it can crash. Callbacks must ONLY set a Lua flag/var; do the real work in
  draw() when it detects the flag. (e.g. comment-balloon UITextViewDelegate sets F.focused
  only; text mutation + resignFirstResponder happen in draw() via enforceCommentFieldLineCap
  — EndScreenFP.lua, shared by the mockup and the production composer)
- openURL_options_completionHandler_(url, {}, nil) — empty table {} works as NSDictionary; nil ok for completion handler
- "app-settings:" opens app's own Settings.bundle page (not Game Center); requires Settings.bundle to show content
- Re-assigning authenticateHandler does NOT call the handler again — bridge ignores it after initial auth cycle
- GKPlayer ID formats: gamePlayerID = modern scoped ID ("A:_..." or "G:..." format); playerID = deprecated old format
  loadPlayersForIdentifiers only works with playerID — gamePlayerID returns 0 results (confirmed)
  Always store BOTH on qMatch: q.opponentId=gamePlayerID, q.opponentPlayerID=playerID
- GKPlayer objects cannot be persisted across app launches — must reconstruct via loadPlayersForIdentifiers(playerID)

## Seasonal Particle Engine (ConfettiEffectsEtc.lua)

```
Reusable seasonal-emoji particle system:
  spawnPathParticles(x,y)  → bursts SeasonConfettiEmoji[season] + generic emoji at (x,y),
                             tuned by Sparkler{} table (spawnFrequency/velocity/spin/size/fade)
  updatePathParticles(dt)  → Main.lua:1206 (every frame, all states)
  drawPathParticles()      → Main.lua:1219, ONLY inside `if STATE_READY or STATE_PLAY`
                             (⇒ pathParticles are invisible in the menu even if spawned there)

Current wiring: spawn is called ONLY from gameplay tile touches (WordLogic.lua:160, :226).
  There is NO season-name particle binding in the menu — not in HaikuMenu.lua, not in git
  history. Menu season name only has drawSeasonScatter() (8 static dots) + poof-on-swipe.
  To make particles burst around the menu season name, one would call spawnPathParticles at
  the title center AND move the drawPathParticles call outside the STATE_PLAY/READY guard.

Also here: startSeasonTransition()/updateSeasonTransition() (0.7s palette fade → STATE_MENU),
  confetti{} full-screen burst (updateConfetti/drawConfetti), SeasonConfettiEmoji table.
```

## Menu Season Word — Ambient Flecks + Poof (SeasonFlecks.lua + TextGoPoof.lua)

```
SeasonFlecks.lua (NEW tab — registered in Info.plist "Buffer Order"):
  Ambient dots drifting around the menu season word (leaves/seeds/snow feel).
  FLECK_COLOR[Spring/Summer/Autumn/Winter] — dedicated palette (NOT Color.uiAccent).
  initFlecks(cx,cy) / updateFlecks(cx,cy,recycle) / drawFlecks(seasonName, fade).
  Per-frame motion (no DeltaTime) to match TextGoPoof's style. Pool = 80.
  Driven from HaikuMenu.drawMenu() Section 1 (STATE_MENU only), centered on
  seasonRect.cx/cy, re-init when seasonIndex changes (seasonFlecksSeason guard).
  fade = TextGoPoof_flecksFade(): 1 in state A, ramps to 0 as haiku fades in
  (1 - alphaB/255), 0 in state B. recycle=false during the sweep so the pool empties.
  Replaced the old static drawSeasonScatter() 8-dot call (no longer drawn).

TextGoPoof.lua poof (swipe → haiku) reworked to DIRECTIONAL DRIFT:
  startPoof: keep only ~50% of lit pixels; per particle vx = P.direction*baseSpd,
    vy = lift (POSITIVE = up in Codea y-up; source brief was y-down), life counts
    UP to maxLife, size 2–3 (unchanged).
  Particle lifetime coupled to the haiku fade-in (2026-08-11 fix): maxLife used to be a
    flat 90–150 frames (1.5–2.5s @60fps) independent of P.alphaB's own fade-in (+6/frame,
    ~42.5 frames/~0.7s to reach 255) — particles badly outlived the haiku's fade, leaving
    dust on screen long enough to read the haiku through before it finished clearing.
    HAIKU_FADE_STEP (=6) and HAIKU_FADE_FRAMES (=255/HAIKU_FADE_STEP) are now named
    constants; maxLife = HAIKU_FADE_FRAMES + random(0,15) (~0.71–0.96s), and P.alphaB's
    own increment reads HAIKU_FADE_STEP too, so the two can't drift apart if either
    changes. Last particle now dies within roughly a quarter-second of the haiku
    finishing its fade — "a split second," not 1–1.8s of extra lingering.
  drawPoofingText ANIM: vx += P.direction*0.04 (drag 0.98), vy += sine float,
    color = P.specsA.color (season accent), full opacity to 40% of life then fade.
  No gravity/ground-bounce anymore. Word is NOT redrawn during ANIM (no word-fade).

Attribution sync (2026-08-09): TextGoPoof_attributionReady() used to gate on a separate
~1.1s timer (POOF_ATTRIB_DELAY) independent of the haiku's own fade — haiku would finish
fading in (~0.7s, P.alphaB ramps +6/frame to 255) and then attribution would pop in
~0.4s later, a visible stagger. Now TextGoPoof_attributionReady() is just `P.state ~= "A"`
(ready the instant the season name starts dissolving) AND HaikuMenu.lua's
drawMenuSeasonPoof() applies TextGoPoof_haikuAlpha() (new getter, mirrors P.alphaB) as
the attribution's own fill alpha — so it fades in on the EXACT same curve as the haiku,
not just an earlier pop-in threshold.
```

## Menu Dice Word Filter (HaikuMenu.lua, 2026-08-09)

```
Section 3's min-word-length dice (menuDiceDisplayWord) spell an actual random SOWPODS
word of length MIN_WORD_LEN, re-rolled every whole second (randomWordOfLength(n) pulls
from WORDS_BY_LENGTH[n], built from the real DICT). Since SOWPODS contains genuine slurs
and profanity as valid Scrabble words (confirmed: 87 exact matches against a standard
moderation blocklist, at lengths 3-6 — NIGGER, FAGGOT, KIKE, SPIC, CUNT, etc. are all
valid SOWPODS entries), this could display something offensive UNPROMPTED to anyone
glancing at the menu.

randomMenuDiceWord(n) wraps randomWordOfLength's list with a retry-away-from-
MENU_DICE_BLOCKLIST loop (25 attempts, then a one-time full-list filter as a fallback
that should never actually trigger). MENU_DICE_BLOCKLIST is the 3-6 letter single-word
subset of the LDNOOBW list (github.com/LDNOOBW/List-of-Dirty-Naughty-Obscene-and-
Otherwise-Bad-Words, MIT, originally Shutterstock's moderation blocklist) — 126 entries,
exact whole-word match only (NOT substring — avoids the Scunthorpe problem).

SCOPE, DELIBERATELY NARROW: this ONLY affects the menu dice display. randomWordOfLength()
itself, DICT, WORDS_BY_LENGTH, and all real gameplay word validation/scoring are
completely untouched — a player finding an off-color word during an actual round is a
different, accepted situation; this is specifically about words appearing unbidden on
the main menu. randomWordOfLength has exactly one caller (the dice display) as of this
writing — if a second caller is ever added, decide per-caller whether it wants the
filtered or unfiltered picker, don't assume.
```

## Menu Title/Season Band (HaikuMenu.lua)

```
drawMenu() Section 1 builds seasonRect spanning the band top→bottom minus a top safe-area
  inset (max(HEIGHT-getTopSafeY(), HEIGHT*0.035, 24)) and a small bottom pad, then calls
  drawMenuSeasonPoof(seasonRect).
drawMenuSeasonPoof(r): season name (specA) + haiku (specB) both CENTER mode + CENTER align
  at (r.cx, r.cy). Font sizes come from menuMeasureFitSize()/menuMaxHaikuFitSize() which
  measure textSize at ref=100 and scale to fill r; haiku size = size at which the season's
  LARGEST haiku fits. Cached in menuFitCache keyed by seasonIndex + floor(r.w)+floor(r.h).
  Season fit box capped to 500x248 so the poof raster image (512x256, TextGoPoof.startPoof)
  never clips.
showRowDividers (pink section boundary lines) default = false.
```

## pointInRect

- Helpers.lua:24 — expects CENTER coordinates: pointInRect(px, py, cx, cy, w, h)
- checks: px in [cx-w/2, cx+w/2] and py in [cy-h/2, cy+h/2]
- ALWAYS store hit rects as {cx, cy, w, h} — passing corner coords silently halves the hit area

## Momentum scrolling on hand-rolled lists (2026-09-08)

```
applyScrollInertia(scrollY, vel, minY, maxY, dt) -> scrollY, vel (Helpers.lua) already existed
  and was already used by ScrollList.lua (exponential-decay deceleration, ~0.5-0.7s fling).
  It just wasn't wired into any of the OTHER, hand-rolled (non-ScrollList) drag-to-scroll
  views — those only ever did 1:1 finger tracking with no momentum after release. Added to
  all of them: RecordsUI.lua (recordsScrollY, shared by both the opponents grid and the
  matches detail list), OverlayPanels.lua drawInfoOverlay (infoScrollY), MatchSelection.lua's
  vs overlay (vsScrollY, shared by both list and friends modes — also gained proper
  maxScroll/clamping, which the vs overlay didn't have at all before this).
  Pattern at each site (do NOT copy blind — each file has its own sign convention for how a
  drag updates scrollY, see below): track velocity during MOVING as dy/dt (ElapsedTime-based,
  matching ScrollList's own approach) using the SAME sign as that file's existing
  `scrollY = scrollY +/- dy` line; reset vel to 0 on a fresh BEGAN; each draw call, when the
  touch id is nil (not actively dragging), call applyScrollInertia before the existing
  clamp-to-[0,maxScroll] lines (kept as a redundant safety net).
  Sign conventions found: OverlayPanels/MatchSelection both do `scrollY = scrollY + dy`
  (vel = +dy/dt); RecordsUI does `scrollY = scrollY - dy` (vel = -dy/dt). Get this backwards
  and a fling will decelerate in the wrong direction (feels like it fights your swipe).
  NOT done: EndScreenFP.lua's balloon color picker (colorPickerScrollY, Main.lua touched()) —
  dormant debug-only UI (SHOW_DEBUG_BUTTON=false in production, unreachable), low value.
```

## Opponent record sync now covers every outgoing turn (2026-09-08)

```
buildRecordSyncForOpponent(oppId, alias, senderId, result) / mergeOpponentRecordFromTurnData
  (opponentRecords.lua) were already fully implemented — every outgoing turn is supposed to
  carry the sender's current W/L totals against this opponent (projected to include the
  outcome when one's known), and the receiver adopts the remote copy when it represents MORE
  total games than the receiver's own local count (or same count but newer + actually
  different) — a max()-style merge standing in for a real server. This already worked for
  buildFinalTurnDataAndOutcome (match finalize) and submitFinalCommentFromEndScreen's
  first-to-play branch (comment pass) — but NOT for beginInitialHandshakeSend (GameCenter.lua),
  the very first turn ever sent for a match under the 2026-09-02 simultaneous-play handshake.
  Since a match can end (e.g. someone quits) before ever reaching either of the other two send
  points, that gap meant some matches would never sync at all. Fixed: handshake's turnData now
  also builds recordSync (result=nil — just current totals, no outcome yet, same as the
  comment-pass branch's usage). All three of this codebase's outgoing-turnData construction
  sites now attach it (confirmed by grepping every `local turnData = {` in GameCenter.lua).
  2026-09-24 merge: the handshake is now built inside attemptLegSend (see "Turn-send relay"),
  so the fix lives there — attachRecordSync() on both the "handshake" and "result" legs.
  Prefers q.opponentId/q.otherId because the opponent may not have a players slot yet.
  Covered by tests/run_tests.lua.
```

## clampPanelTopToSafeArea (Helpers.lua, 2026-09-07)

```
Every full-screen overlay panel (end screen, records, info, generic alert, GC sign-in/error,
vs overlay) is CENTER-anchored (panelY, panelH). On notched/Dynamic-Island devices a
tall-enough panel's top edge used to land inside layout.safeArea.top (getTopSafeY()).
clampPanelTopToSafeArea(panelY, panelH, topPad=12) pushes the top edge down just enough to
clear it, taking ALL the needed height from the BOTTOM: newPanelH = oldPanelH - overlap,
newPanelY = oldPanelY - overlap/2 (equivalently: top moves down by `overlap`, bottom stays
exactly where it was). No-op when the panel doesn't reach that far already (most phones in
portrait with a small panel).
  Because every one of these panels computes its top-anchored content (titles, avatar rows,
  header bands) as fixed-pixel offsets FROM innerTop (= panelY+panelH/2-pad), and innerTop
  moves down by exactly `overlap` under this formula while innerBottom is untouched, all that
  top content shifts down by the same amount WITHOUT shrinking — the lost height shows up
  entirely in whatever sits below (a scroll list gets shorter, or bottom padding shrinks).
  The one exception is anything computed as a raw fraction of panelH directly (e.g. EndScreen
  .lua's g.cardPadV = panelH/20) — those shrink by a proportionally tiny amount (a few px);
  not visually "the top area" and accepted as within tolerance.
Call sites (all add one line right after computing panelY/panelH, before deriving anything
  else from them): EndScreen.lua calculateEndScreenDimensions(), OverlayPanels.lua
  drawInfoOverlay()/drawColorInspectorOverlay()/drawGCSignInOverlay()/
  drawGCMatchmakerErrorOverlay(), RecordsUI.lua drawRecordsOverlay(), HaikuMenu.lua
  drawGenericAlert(), MatchSelection.lua _vsPanelGeom().
Verified visually (About panel screenshot, iPhone 16e/Dynamic Island sim): panel top clears
  the status bar/notch area; bottom button position unchanged.
```

## Global Default Font (Main.lua, 2026-08-09)

```
GLOBAL_UI_FONT ("HelveticaNeue-BoldItalic") is set once per frame at the very top of
draw() (right after background(Color.bg), before any state routing) — the deliberate
ambient default for the whole app. Anything that draws text() WITHOUT its own font()
call inherits this automatically (Codea's font() state is global/persistent, not scoped
to a function unless wrapped in pushStyle()/popStyle()).

Origin: this exact font used to be ONLY on the not-yet-typed speech-balloon placeholder
(EndScreenFP.lua positionCommentField()) — and it LEAKED into everything drawn after it
each frame because that call site never wrapped font() in pushStyle()/popStyle(). The
leak was fixed (positionCommentField now pushStyle()-wraps its placeholder draw) and the
font was simultaneously promoted to a deliberate, permanent default instead — same visual
effect, but consistent from frame 1 rather than only after a composer first ran.

EXCEPTIONS (each pins its own font() explicitly, so GLOBAL_UI_FONT never reaches them):
  - HaikuMenu.lua (the whole main menu) — every text() call already had its own font()
    (Georgia/Georgia-Bold/Georgia-Italic/HelveticaNeue-Bold) before this change.
  - OverlayPanels.lua drawInfoOverlay() (About panel) — same, already fully explicit.
  - EndScreenFP.lua drawSpeechBalloon() — the ACTUAL balloon text once typed/submitted;
    already pushStyle()-wrapped with its own font("HelveticaNeue"), independent of this.
  - Dice/tile letters — GLOBAL_UI_FONT_DICE ("Helvetica", i.e. what they rendered as
    before this change existed — none of these ever had an explicit font() call, so
    "Helvetica" is Codea's own engine default, now pinned explicitly instead of left
    implicit): Board.lua drawBoard(), Helpers.lua drawBoardPreview() (end-screen board
    thumbnail), RecordsUI.lua drawBoardThumbnailFromTiles() (records-overlay match
    thumbnails).
Everything ELSE (HUD, word list, ready-screen "tap to start" message, records overlay
non-thumbnail text, alerts, GC overlays, etc.) inherits GLOBAL_UI_FONT — this was a
deliberate, broad decision, not an oversight; verify with a fresh screenshot (not just
code read) before assuming any specific screen kept its old look.
```

## Gameplay Board Layout (computeGridLayout, Board.lua)

```
computeGridLayout() returns tileSize, startX, startY, boardGap, bgSize (4th/5th values
  added 2026-08-08). Each tile is drawn at 95% of its cell (drawBoard: w*0.95,h*0.95 —
  halved from 90% same day, "halve the dice-to-dice gap too"), so the OUTERMOST tiles sit
  0.025*tileSize inside their cell edge before any panel padding — ignoring this factor
  entirely was a first-pass bug caught only by screenshotting + pixel-measuring the actual
  render (the two gaps LOOKED plausible from the formula alone but measured 25px outer vs
  34px inner on device at the original 90%/0.1 setting). Fix: visibleGridWidth =
  boardSize*tileSize - 0.05*tileSize (span from leftmost tile's visible left edge to
  rightmost tile's visible right edge — what the eye reads as "the letters"). boardGap =
  (WIDTH - visibleGridWidth) / 4, bgSize = visibleGridWidth + 2*boardGap.
  drawBoard()/drawReadyMessage() set bgW=bgH=bgSize verbatim (no re-derivation) — this makes
  screen↔panel and panel↔letters both equal boardGap, algebraically, for every boardSize,
  regardless of whether width or height constrained tileSize.
  Width budget for tileSize itself uses a separate constant boardEdgeGap=4 (computeGridLayout
  local, NOT the global sideMargin=40 used elsewhere for HUD margins; halved from 8 same day
  as the 95% tile scale — keep both in sync, they were a single "halve every board gap"
  request) — this is the MINIMUM gap target, used only to size the grid as large as possible;
  boardGap (actual, returned) can come out larger than 4 if height (not width) ends up the
  binding constraint. Verified on-device (6x6): outer/inner both 15px (was 29px pre-halving),
  dice-to-dice gap ~10px (was ~18-20px).
  drawReadyMessage() must read bgSize from computeGridLayout(), not recompute it — must stay
  numerically identical to drawBoard()'s panel size or the "tap to start" panel misplaces.
```

## Diagnostic Logging

| concern | file | detail |
|---|---|---|
| logging system | Main.lua ~49 | `devLog()`, `print = devLog`, ring buffer, `_flushLogBuffer()` |
| ring buffer key | Main.lua | `DevLogBuffer` in `saveLocalData`, JSON array of last 200 lines |
| system log access | CLI | `xcrun simctl spawn $SIM log show --last Ns --predicate 'process == "Quozzy"'` |
| plist access | CLI | `plutil -p <container>/Library/Preferences/<bundle-id>.plist \| grep DevLogBuffer` |

## Memory Leak: uncached placeholder-avatar textures (Avatars.lua, 2026-08-09)

```
Symptom reported: the app progressively slowed down the longer it stayed open, and
eventually got OOM-killed by Xcode/iOS. Root cause: unknownPlayerAvatar(size, bgColor)
(the "?" placeholder rendered for an avatar that hasn't loaded) called image(size,size)
— a new GPU texture — on EVERY call, with no caching. drawAvatarCircle()'s nil-avatar
fallback calls it, and several call sites invoke drawAvatarCircle() with a possibly-nil
avatar EVERY FRAME with no gate: drawEndUpperRightAvatarsOnly() (end-screen avatars, runs
every frame STATE_END is up) and RecordsUI.lua's per-opponent avatar draw (every frame
the records overlay is open) were the two live per-frame call sites found. Any avatar
that hadn't finished loading (or never resolves — network hiccup, GC not authenticated,
etc.) meant a brand new never-freed texture every single frame for as long as that screen
stayed open — confirmed as the leak by adding a cache and brute-force-calling
unknownPlayerAvatar 1000 times in a QA test: 1000 calls → 2 GPU allocations after the fix
(one per distinct size), vs. 1000 before.

Fix: unknownAvatarImageCache (global table) keyed by "size|r,g,b,a" (the color IS part of
the key because Color.uiAccent repaints on every season change — same size across two
different seasons must still get two different cached images, not a stale color). Checked
at the top of unknownPlayerAvatar(), populated right before return. Small, bounded cache
(at most a handful of distinct size/season combinations ever get used) — nothing like the
unbounded per-frame growth it replaced.

If memory pressure resurfaces, the next places to check are the OTHER un-gated image()/
mesh() call sites (grep for `image(` across the repo) for the same missing-cache pattern,
and recordsThumbCache (RecordsUI.lua) — that one IS cached, but grows one entry per
distinct match thumbnail ever viewed with no eviction, which is a slower, different-shaped
problem (bounded by match history size, not frame count) worth revisiting if it matters.
```

## Turn-Based Comment Speech Balloons (EndScreenFP.lua)

```
drawEndScreenSpeechBalloons(model, layout)  ← end-screen comment overlay
  guard: return unless model.commentUI.hasAnyComment
  reads model.commentUI = { hasAnyComment, showBalloons, opponentComment, localComment }
  per-balloon guard: draws opponent balloon only if opponentComment~="" (same for local)
                     → NO balloon renders for a nil/empty comment (skipped turn)
  opponent balloon = TOP (originator), local balloon = BOTTOM (responder, stacked below)
  colors: fill=Color.uiAccent, outline=Color.tileText (dark seasonal ink), text=Color.panelBG
  tail direction: anchored to avatarLayout from getEndUpperRightAvatarLayout (EndScreenFuncs.lua)
    opponent tail → avatarLayout.opponentX/Y ; local tail → avatarLayout.localX/Y
    avatar order (getEndUpperRightAvatarLayout): originator/opponent = LEFT+higher+bigger,
      responder/local = RIGHT+lower+smaller  (so the responder tail is rightmost)
    local tail base shifted +18 right → sits at first balloon's right end (least text overlap)
    ui.localTailUsesOpponentSlot (2026-07-19, drawEndScreenSpeechBalloons model.commentUI
      flag, default false — existing callers unaffected): BOTH avatars always draw
      regardless of this flag (getEndUpperRightAvatarLayout/drawEndUpperRightAvatarsOnly
      take no visibility args — an earlier version of this fix hid the opponent avatar
      when true, which was wrong; the avatar circles never change, only the tail does).
      When true, the LOCAL balloon's tail X uses avatarLayout.opponentX (no +18) — the
      same X the opponent balloon's tail uses — instead of avatarLayout.localX + 18; Y
      stays avatarLayout.localY (balloon still sits in the normal bottom slot). This is
      what makes mockup scenario 1 (initiator composing, nobody has spoken yet, so the
      lone balloon reads as the FIRST word) visually distinct from scenario 3 (opponent
      played but stayed silent — a real reply-shaped silence) even though both show one
      grey placeholder balloon.
  both tails: tailBaseWidth=18, outlineWidth=7, cornerRadius=16, tailLength 43*(2/3)(opp)/
    40*(2/3)(local) — shortened to 2/3 of the original 43/40 on 2026-07-20, applies to EVERY
    balloon (mockup and production alike, not scenario-gated — this one's a real renderer change)
  height: each balloon is sized to its wrapped text (measureSpeechBalloonText), capped at
    maxBalloonLines=3 (then ellipsized). Opponent is TOP-anchored (y=boardBottom-14-bH — same
    "14" offset as the solo-local fallback below, 2026-07-19, was "-4" and sat visibly higher
    than a solo balloon; unified so the topmost balloon lands at the same height whether it's
    alone or has a second balloon stacked under it) so it GROWS DOWNWARD; local's
    y=oppRect.y-localGap-bH (localGap = 14 + ui.localGapExtra, default extra 0) sits below
    opponent's bottom, so it moves DOWN as opponent grows and itself grows downward. No manual
    restacking needed. ui.localGapExtra (2026-07-19, tuned down twice same day after review:
    16 → 16/3 → 16/6): mockup scenario 2 sets 16/6 (≈16.7 total, barely more than the default
    14) so its centered, tail-less composer reads as visually separate from the opponent's real
    comment above it rather than nearly touching at the default 14. Scenario 6 (both commented,
    normal staggered/tailed layout, 2026-07-20) sets the SAME 16/6 for visual consistency —
    only the gap matches between the two scenarios, not centering or tail suppression.
  ui.oppBodyXNudge / ui.localBodyXNudge (2026-07-20, default 0 each): shifts that balloon's
    BODY rect.x only, exploratory-only so far (mockup scenario 6: opp -8, local +8 — tuned down
    from an initial -10/+10 same day, "pull each balloon 2px back from the edge it was
    overflowing"). Deliberately does NOT touch the tail: opponent's tailAnchorOverrideX stays
    avatarLayout.opponentX and local's stays localTailX, both computed independently of rect.x,
    so the tail tip stays exactly where it was — only the body slides under it.
  ui.localTailXNudge (2026-07-20, default 0): shifts ONLY the local balloon's tail X (added to
    localTailX above), independent of ui.localBodyXNudge which shifts the body. Mockup scenario
    6 sets -9 — half of tailBaseWidth (18) — moving the lower balloon's tail left of its normal
    avatarLayout.localX+18 anchor. Scenario 5 (solo local balloon, real text, otherwise
    centered/untouched) also sets -9 so its tail lands at the exact same X as scenario 6's
    lower balloon — same base formula + same nudge, so it's identical by construction, not a
    visual approximation.
  solo centering: when only ONE balloon is visible (comment~="" AND its show flag on), it is
    horizontally centered (x=panelX-bubbleW/2); both visible → staggered left/right. Tail stays
    put across the shift (base anchored to avatar X, which is inside the body either way).
    ui.centerBothBalloons (2026-07-19, default false): overrides the above so BOTH balloons use
      the centered X regardless of how many are shown — a no-op for solo cases (already
      centered), only changes the "both shown" case. Used by mockup scenario 2 so the
      opponent's real comment reads as centered/standalone rather than staggered against an
      empty composer.
  ui.suppressLocalTail (2026-07-19, drawEndScreenSpeechBalloons model.commentUI flag, default
    false): local balloon draws as a plain rounded rect with NO tail triangle at all (see
    drawSpeechBalloon opts.noTail below). Used by mockup scenario 2's composer balloon —
    paired with centerBothBalloons so it reads as a plain centered input box under the
    opponent's (real, tailed) comment, rather than a second speech bubble competing for the
    same avatar-pointing visual language.

drawSpeechBalloon(rect, text, tailAnchorX, tailAnchorY, tailSide, fill, outline, opts)  ← single balloon
  opts.lines (precomputed, already ≤maxLines) is used for drawing; opts.maxLines only feeds the
  fallback wrap when opts.lines is absent. wrapSpeechBalloonText(txt,w,fs,maxLines) caps + ellipsizes.
  opts.noTail (2026-07-19, default false): skips ALL tail geometry (fill triangle, border tail
    mesh, tip cap circle) — just the body rounded-rect (fill) + expanded rounded-rect (border)
    + text. tailAnchorX/Y and tailSide are ignored when set.
  FILL: sharp-point tail triangle (P1,P2,tip) + body rounded-rect
  BORDER: two outward-offset side strips (uniform perpendicular width, any lean)
          + line-cap circle (radius=outlineW) at the sharp tip  ← rounds ONLY the outline
          + expanded rounded-rect (cr+outlineW). Border drawn behind fill (rim = stroke).
  baseY overlaps INTO body (rect.y+rect.h-2 / rect.y+2) so tail+balloon fills merge (no seam)
  NOTE: fill point stays sharp; only outline is rounded. No fill cap circle (that read as a "ball").
```

### drawEndScreenSpeechBalloons — model.commentUI fields

```
Optional overrides (used by the mockup; backward-compatible — callers that set
none keep the original single-toggle, single-fade, both-balloons behavior):
  suppressText        → opponent balloon draws shape only (transparent text color)
  suppressLocalText   → same for the local/bottom balloon
  fillOverride        → replaces Color.uiAccent for BOTH balloon fills (legacy shared)
  strokeOverride      → replaces Color.tileText for BOTH balloon outlines (legacy shared)
  oppFillOverride / oppStrokeOverride     → per-balloon; win over the shared override
  localFillOverride / localStrokeOverride → per-balloon; win over the shared override
  showOpponent / showLocal (default true) → per-balloon visibility, gated by showBalloons.
    Each fades independently: opp uses endScreenSpeechBalloonAlpha, local uses
    endScreenLocalBalloonAlpha. Both rects are still COMPUTED even at alpha 0, so
    hiding one balloon does NOT reposition the other (stacking stays stable).
  localTailUsesOpponentSlot (default false) → local balloon's tail X uses avatarLayout.opponentX
    instead of avatarLayout.localX+18. See "tail direction" above.
  centerBothBalloons (default false) → both balloons use the centered X regardless of how many
    show, instead of staggering when both are visible. See "solo centering" above.
  suppressLocalTail (default false) → local balloon draws with NO tail at all (drawSpeechBalloon
    opts.noTail). See "both tails" above.
  localGapExtra (default 0) → extra px added to the 14px stacking gap below the opponent
    balloon. See "height" above.
  oppBodyXNudge / localBodyXNudge (default 0 each) → shifts that balloon's BODY rect.x only,
    tail unaffected (tail anchors are computed independently of rect.x). See "solo centering" above.
  localTailXNudge (default 0) → shifts ONLY the local balloon's tail X, independent of
    localBodyXNudge. See "tail direction" above.
  All of the above default to their no-op value, so existing/production callers that set none
  of them are unaffected — every one is currently exercised only by BALLOON_MOCKUP_STATES
  entries (EndScreenFP.lua), not by production's buildEndScreenModel().
Side effects: sets globals endScreenOppBalloonRect / endScreenLocalBalloonRect =
  each balloon's screen rect (or nil when its comment is empty) so callers can
  position a native view over it.
```

### Balloon color schemes + color picker (dev) — 2026-08-10

```
Muted colors (2026-08-10): the balloon fill/stroke/text were hardcoded to Color.uiAccent /
  Color.tileText / Color.panelBG (drawEndScreenSpeechBalloons) and, for the placeholder/
  inactive composer balloon, a flat hardcoded grey (214,214,214 fill / 168,168,168 stroke,
  set in 3 places: buildEndScreenModel's commentUI, drawBalloonMockupOverlay scenario 2's
  composing-off branch, and updateCommentField's native tv.textColor). uiAccent is a bright/
  saturated per-season color meant for buttons, not a big balloon fill — it read as visually
  loud against the rest of the end screen. Replaced with BALLOON_COLOR_SCHEMES.

BALLOON_COLOR_SCHEMES (EndScreenFP.lua, global array of 10) — each entry is
  { name, build(C) } where build takes the ACTIVE Color table and returns
  { fill, stroke, text, placeholderFill, placeholderStroke } via blendColor(a,b,t)
  (Helpers.lua — linear color interpolation). Built LIVE from Color every call (not
  hardcoded per-season) so every option auto-translates across seasons. #1 "Soft Accent"
  #5 "Grid Wash" was CHOSEN (2026-08-11) as the permanent default (balloonColorSchemeIndex=5);
  #10 "Original (baseline)" reproduces the pre-2026-08-10 look (uiAccent fill / panelBG text /
  flat grey placeholder) for
  side-by-side comparison in the picker. currentBalloonColorScheme() (global) resolves
  BALLOON_COLOR_SCHEMES[balloonColorSchemeIndex] against the live Color table — called by
  drawEndScreenSpeechBalloons (defFill/defStroke/bText), buildEndScreenModel's
  composingOffFill/Stroke, drawBalloonMockupOverlay scenario 2's composing-off override, and
  updateCommentField's native typed-text color — so picking a scheme in the debug picker
  changes the REAL end-screen renderer everywhere balloon colors are drawn, not just a preview.

drawBalloonColorPickerOverlay() [EndScreenFP.lua] — scrollable list of all 10 schemes,
  reachable via the 🐛 button (temporarily reassigned from the scenario mockup, see below).
  Each row renders TWO live balloons via the real drawSpeechBalloon primitive (noTail=true):
  an "active" sample (left, sample text "Great game, rematch?") and a "placeholder" sample
  (right, "tap here to comment") — so both states the muting applies to are visible side by
  side per candidate. Manual drag-to-scroll + tap-slop (colorPickerScrollY/ScrollTouchId/
  TouchStartX/Y/TouchMoved, Main.lua globals), same pattern as RecordsUI.lua's opponent/match
  lists — NOT the ScrollList class, which swallows short taps as zero-distance drags and would
  make row selection impossible. Tapping a row sets balloonColorSchemeIndex immediately (takes
  effect next frame, real end screen included). Row hit rects: colorPickerRowRects[i] =
  {x,y,w,h} (CORNER-style), rebuilt every draw call, only populated for currently-visible rows
  (iterate with pairs(), not ipairs() — the table has holes for culled rows). Selected row gets
  a thicker Color.uiAccent2-bordered card (outline-only card pattern from RecordsUI.lua's
  _drawRowCard: an outer border-colored drawRoundedRect + an inner panelBG-colored one on top).
  "preview on full end screen" button → closes the picker and opens the existing 7-scenario
  balloon mockup (balloonMockupOverlay=true, mockupScenarioIndex=6 "both commented") so the
  picked scheme can be seen in full end-screen context (avatars, board, both balloons); no
  path back to the picker from there — reopen via the 🐛 button. "close debug screen" just
  dismisses. colorPickerGeom (global, rebuilt each draw call) holds the close/preview button
  rects + list viewport, read by Main.lua's touch handler.
  GOTCHA hit this build: textAlign(LEFT) has NO effect while textMode(CENTER) is active — the
  given (x,y) stays the CENTER of the whole text block regardless of textAlign, so a
  textMode(CENTER)+textAlign(LEFT) row label got its front clipped off by clip() (only the
  tail of the string was inside the block's right half). Fixed by using textMode(CORNER)
  (bottom-left anchor, flows upward) for that one left-anchored label instead — every other
  label in this file's debug overlays uses textMode(CENTER)+textAlign(CENTER) together, which
  is the only combination that reliably means what it looks like it means here.

Gating (2026-08-11, reverted to steady state now that a scheme is chosen): HaikuMenu.lua's
  key=="debugDialog" opens balloonMockupOverlay again (as it did before 2026-08-10), not the
  color picker. SHOW_DEBUG_BUTTON is back to false. The picker itself is NOT deleted — it's
  dormant opt-in QA tooling for re-tuning later: set balloonColorPickerOverlay=true directly
  (e.g. temporarily re-point debugDialog at it, or add a QA hook in setup()) to reopen it.
```

### Dev mockup = comment-entry prototype (menu 🐛 button)

```
Panel + board + avatars (2026-07-19): drawBalloonMockupOverlay() used to hand-roll its
  own drawRoundedRect panel and an avatar-only draw (no board preview), which drifted
  visually from the real end screen. Fixed by extracting drawEndScreenPanelBackground(layout)
  (sprite-or-fallback panel bg, used by both) and having the mockup call the SAME
  drawEndTopRowContent() the real end screen uses (draws board preview + avatars in one
  shot) instead of a partial reimplementation. useTurnBased is force-set true for the
  duration of that one call (then restored) since avatars are gated on it inside
  drawEndTopRowContent and comments are a turn-based-only feature anyway — this also
  means the mockup no longer draws the single-player score line (correct: production
  doesn't either, in the 2P state comments actually appear in). Board preview pulls tiles
  from currentQMatch.boardTiles, falling back to the live `board` global (still populated
  at STATE_MENU from the menu's own board preview) — so it renders even with no match loaded.
  Panel geometry (layout.panelX/Y/W/H) was ALREADY numerically identical between mockup and
  production (both read the same cached endScreenLayout) — the visual mismatch was the
  panel's fill style + missing board/avatar chrome, not the size.

7-state scenario picker (2026-07-19, replaced the old 4-button free-toggle design):
  the old "show/hide balloon 1", "show/hide balloon 2", "turn on/off text entry" buttons
  were three INDEPENDENT toggles — 8 combinations, several of which the real game never
  produces (e.g. both balloons simultaneously grey/placeholder — the opponent balloon is
  NEVER live-typed or grey in production, it's only ever absent or an already-submitted
  themed comment). Replaced with BALLOON_MOCKUP_STATES, a fixed array of the 7 actual
  situations the end screen can be in (see "Turn-Based Comment Speech Balloons" above for
  the states themselves). Each entry is a COMPLETE valid snapshot (opponentComment string
  or nil, localComposing bool, localComment string or nil, plus optional per-entry overrides:
  placeholder (composer placeholder text, default "tap here to comment" (2026-08-09; was
  "tap to comment on this match") — scenario 2 uses "tap to reply"), localTailUsesOpponentSlot, centerBothBalloons, suppressLocalTail,
  localGapExtra — see drawEndScreenSpeechBalloons above for what each does) — picking one
  can't land on an impossible combination by construction. mockupScenarioIndex (global, 1-7) selects the
  active entry; drawn as 7 small numbered chips (mockupChipRects, direct-jump, not
  prev/next) so QA can A/B any two states in one tap each, plus a caption showing the
  active entry's label. Only entries with localComposing=true ever create/show the native
  UITextView (commentFields[2]) — historical entries (4/5/6) just pass canned text through
  suppressLocalText=false so the renderer draws it exactly like an already-submitted
  comment in production. commentFields[1] (opponent) is fully unused now — the opponent
  balloon is always plain model text via drawEndScreenSpeechBalloons, never a live field.

  scn.activeOverrides (2026-07-20, scenario 2 only): once real text has been typed into the
    composer (localDraft ~= "", not just focus), scenario 2's layout fields (suppressLocalTail,
    centerBothBalloons, oppBodyXNudge, localBodyXNudge, localTailXNudge) are swapped for the
    override table's values — currently set to exactly scenario 6's values, so the composer
    visibly "becomes" a real reply (tail back, both balloons shift to the staggered
    positions) the moment you type something. This is purely a function of the CURRENT
    frame's text content (drawBalloonMockupOverlay computes `eff` fresh every frame from
    scn's base fields, then overlays activeOverrides only if hasComment) — there's no
    separate "was previously typed" state to track, so clearing the field back to empty
    reverts automatically on the very next frame, the same code path as never having typed
    anything. Implemented via a local `eff` table (the merged/effective values) that the
    model construction reads instead of scn directly for those 5 fields.

drawBalloonMockupOverlay()  [EndScreenFP.lua] — REUSES drawEndScreenSpeechBalloons.
  real endScreenLayout (ensureEndScreenLayout is screen-size-only, safe on menu)
  + placeholder avatars (drawEndUpperRightAvatarsOnly, genericOpponentAvatar), same as
  production (see panel/board/avatar note above).

  For composing entries the local balloon has two visual states (active = the field is
  focused OR has text): OFF/placeholder = fill=light gray (214) opaque, outline=(168)
  opaque via localFillOverride/localStrokeOverride, shape-only with a Codea-drawn
  placeholder (Color.tileText @ 80%, bold italic) behind the empty view; ON/active =
  normal seasonal colors, the UITextView shows the typed text (Color.panelBG).

  Native UITextView (commentFields[2] — slot 3 is the production composer, see
    "Production Comment Composer" section below; slot 1 is unused, see above) shows the
    VISIBLE multi-line text with a real caret (a UITextField can't wrap). The balloon is
    drawn SHAPE-ONLY (suppressLocalText=true) while composing and sized to the typed
    text, so the shape grows to fit.
    - font = balloonFontSize (layout.cardHeaderH*0.44, matches the renderer) so native
      wrapping ≈ the balloon's measured wrapping → the shape fits the text; lineFragmentPadding=0
    - 3-LINE HARD CAP (enforceCommentFieldLineCap, runs in draw(), shared with production):
      each frame it re-measures the field text with wrapSpeechBalloonText(text, panelW-42,
      balloonFontSize); if it would wrap to a 4th line, tv.text is reverted to the field's
      last ≤3-line value (F.lastValid) — so a 4th line is blocked. ALSO blocks a near-full
      3rd line: when the wrap is exactly 3 lines and the last line's width is within ~5
      chars (textSize("nnnnn")) of wrapWidth, it is treated as overflow too. The native
      UITextView wraps slightly differently than this Lua measure, so a 3rd line filled to
      the edge (e.g. after adding an ellipsis) could sneak to a 4th line in the view while
      this check still counted 3; the 5-char margin keeps them in sync.
      On block F.flash is set to 0.22s, which turns the native text RED
      (color 224,48,48) until it decays. (scrollEnabled=true is left on but mostly moot now that
      input is capped.) Return-to-dismiss is also handled here: any "\n" stripped + resignFirstResponder
      (does NOT submit/close anything — see "Production Comment Composer" below).
    - ObjC-callback safety: the UITextViewDelegate callbacks (textViewDidBegin/EndEditing_) ONLY
      set the Lua F.focused flag. ALL UITextView mutation (text revert, newline strip,
      resignFirstResponder) is done in draw() via enforceCommentFieldLineCap — never from a
      callback (calling UIKit/Codea from an objc callback can crash the draw cycle). Params are
      type-prefixed (oTV). ONE shared delegate; dispatches per view via tv.tag (=2/3 now).
    - host view = objc.viewer.view.subviews[1]; frame via codeaToUIKitRect (y-flip), re-set
      each frame from the (growing) balloon rect
    - ASSIGN Codea color() DIRECTLY to UIColor props (tv.textColor/backgroundColor);
      objc.UIColor:colorWithRed_green_blue_alpha_ was unreliable for textColor here
    - no keyboard avoidance needed (balloons sit high; keyboard covers the bottom)
    - teardownMockupTextField() (global) called from Main.lua on close tears down slot 2 only
    - UITextView top-aligns its text (vs the renderer centering) — negligible while the shape
      is sized to the text; only shows as a little bottom slack at the balloon min-height

  Bottom controls (rects stored as globals, handled in Main.lua touched()):
    7 chips (mockupChipRects[1..7]) → mockupScenarioIndex = tapped index (direct-jump)
    "close debug screen" (mockupCloseBtnRect) → dismiss (teardown + balloonMockupOverlay=false)
    Tap-anywhere-to-dismiss was REMOVED; only "close debug screen" dismisses the OVERLAY.
    Tap-outside-to-unfocus (2026-07-20): any tap that isn't a chip or the close button, while
      commentFields[2].focused is true, calls tv:resignFirstResponder_() directly — same
      effect as hitting Return in enforceCommentFieldLineCap (unfocus only, doesn't submit or
      close anything). Safe to call directly here since touched() is a normal Codea callback,
      not an objc delegate callback (the "never call UIKit from an objc callback" rule doesn't
      apply). The native UITextView already eats its own taps via UIKit hit-testing before
      touched() ever sees them, so reaching this branch already means the tap landed outside
      the field's frame (br inset by 6px, so a tap in that 6px margin also unfocuses).

  Gating: BALLOON_MOCKUP_DEV (auto-opens at launch + forces Summer/teal palette + skips
    CTBM/GameCenter bootstrap so no GC modal over QA; FALSE in production, Main.lua:~114)
    and balloonMockupOverlay (menu 🐛 button, HaikuMenu key=="debugDialog", live season).
  SHOW_DEBUG_BUTTON (Main.lua:~130, FALSE in production): gates the 🐛 button itself — when
    false, HaikuMenu.lua never draws it and never sets menuHitRects.debugDialog, so it can't
    be tapped even by coordinate. Added 2026-08-08 for shipping: the button previously drew
    unconditionally on the live main menu with no flag at all. Flip to true locally for QA.
    (Briefly repointed at the balloon color picker 2026-08-10/11 while choosing a scheme;
    reverted to opening this mockup once "Grid Wash" was picked — see color picker section above.)
  (old interactive tuner DebugBalloonPanel.lua was DELETED — removed from Info.plist Buffer Order)
```

| concern | file | function |
|---|---|---|
| comment balloons draw | EndScreenFP.lua | drawEndScreenSpeechBalloons(), drawSpeechBalloon() |
| balloon color schemes | EndScreenFP.lua | BALLOON_COLOR_SCHEMES, currentBalloonColorScheme() |
| balloon color picker (dev) | EndScreenFP.lua | drawBalloonColorPickerOverlay() (dormant; not wired to 🐛 by default, see above) |
| balloon dev mockup | EndScreenFP.lua | drawBalloonMockupOverlay() (menu 🐛 / BALLOON_MOCKUP_DEV) |
| end-screen avatar layout | EndScreenFuncs.lua | getEndUpperRightAvatarLayout(), drawEndUpperRightAvatarsOnly() |

## Production Comment Composer + End-Screen Rematch Button (2026-07-15)

```
The OLD single-line UITextField composer (sat over layout.playAgainRect, tap-to-focus
via Lua rect check, Return-to-submit) was REPLACED by a UITextView embedded directly
in the local player's speech balloon.

IMPORTANT (2026-07-15 correction): the first pass at this reimplemented the mockup's
field logic in parallel (its own ensure/update functions) instead of reusing it, and
the reimplementation silently dropped the placeholder-draw call and diverged in other
small ways — invisible "tap to comment" text, misaligned content. Fixed by GENERALIZING
the mockup's own functions in place and having BOTH the mockup and production call the
identical code — not two versions of the same logic. If this composer needs further
changes, edit the SHARED functions below; do not add a third parallel implementation.

commentFields (global table, [i] = {tv, focused, flash, lastValid}) [EndScreenFP.lua,
  right before drawBalloonMockupOverlay — must be after wrapSpeechBalloonText, which
  enforceCommentFieldLineCap calls]
  Slots 1/2 = dev mockup (opponent/local). Slot 3 = production end-screen local composer.
  Declared as a plain global (no `local`) specifically so teardownEndScreenCommentField()
  — defined earlier in the file, called cross-tab from EndScreen.lua — can reach it
  despite textual ordering (Codea cross-tab global pattern: locals are chunk-scoped,
  globals resolve at runtime regardless of definition order).

  Shared functions (all take a slot index `i`, so one code path serves every caller):
    ensureCommentFieldDelegate() / ensureCommentField(i, fontSize) — creates the UITextView
    updateCommentField(i, rect, shown, fontSize, textEntryEnabled) — shows/hides/positions
    enforceCommentFieldLineCap(i, fontSizeValue, wrapWidth) — 3-line hard cap + red flash
      (RETURN KEY: strips itself + resigns first responder ONLY — does NOT submit or close
      the end screen; changed 2026-07-15, previously Return == commit-and-exit)
    positionCommentField(i, balloonRect, shownFlag, activeFlag, placeholderText,
      fontSizeValue, textEntryEnabled, setHitRect) — positions the field AND draws the
      Codea placeholder (bold italic, tileText@80%, dead-centered) behind it when inactive
    teardownMockupTextField() — tears down ONLY slots 1/2 (loop is `for i=1,2`, not
      `#commentFields`, so it never touches slot 3)
    teardownEndScreenCommentField() — tears down ONLY slot 3

  Production entry points (called from drawEndScreenFP/drawEndScreenWith):
    enforceEndScreenCommentDraft(layout) — must run BEFORE buildEndScreenModel() so this
      frame's typed text feeds this frame's balloon sizing, not next frame's (the mockup
      avoids this ordering issue by doing enforce→build-model→draw inline in one function;
      production splits across drawEndScreenFP/drawEndScreenWith so needs the explicit split)
    positionEndScreenCommentField(model, layout) — called after drawEndScreenSpeechBalloons
      (needs endScreenLocalBalloonRect, which that call sets as a side effect)
    Both gated on `useTurnBased and not endScreenCommentFieldTornDown` — single-player end
    screens never touch slot 3 at all (no wasted UITextView creation).

buildEndScreenModel() commentUI, while composing (canComposeComment==true):
  localComment  = live draft (endScreenCommentDraft) or placeholder text (so the balloon
                  renders/grows even before any text exists)
  suppressLocalText = true (native UITextView draws the real text on top)
  localFillOverride/localStrokeOverride = grey "off" colors until focused or has text
                  (composingActive = commentFields[3].focused or draft~="")
  Once submitted, canComposeComment goes false and the SAME balloon flips back to normal
  rendering of the real persisted pLocal.comment — no separate code path.

  Also fixed here: commentInfo.isResponderTurn (referenced by the old placeholder-text
  ternary) never actually existed on currentFinalCommentPhase()'s return table — it returns
  `opponentPlayed`. Placeholder logic now reads commentInfo.opponentPlayed correctly.

  placeholderText derivation (2026-08-09 fix): commentInfo.opponentPlayed alone is NOT
  enough to justify "Add a reply to their comment" — the opponent may have played their
  turn and left NO comment, in which case there's nothing to reply to. Now gated on
  `commentInfo.opponentPlayed and opponentComment ~= ""` (hasOpponentComment); anything
  else (including the initiator's very first comment, and a responder whose opponent
  stayed silent) gets the generic "tap here to comment" instead.

BALLOON VISIBILITY (endScreenSpeechBalloonsVisible, EndScreen.lua handleEndScreenTouch) —
  reworked 2026-08-11 from a restricted-region TOGGLE to an ANY-TAP-HIDES + narrow-tap-SHOWS
  split, since users kept accidentally leaving the composer/balloons up and cluttering the
  screen:
  - HIDE: any tap (t.state==BEGAN) anywhere on the end screen, while balloons are currently
    visible and endScreenHasVisibleBalloons() is true, sets endScreenSpeechBalloonsVisible=
    false. Does NOT consume the touch — runs as a side effect before the close button / card
    gesture checks, so those still work normally off the same tap. Safe while composing: a
    live composer's native UITextView intercepts taps on itself via UIKit hit-testing before
    they reach Codea's touched(), so this can't yank the keyboard away mid-keystroke; a tap
    elsewhere just hides the draft balloon (endScreenCommentDraft itself is preserved).
  - SHOW: a deliberate, narrow tap on the small grey "comments" affordance (EndScreenFP.lua
    drawEndScreenSpeechBalloons, italic Color.greyCaption text, drawn under the LOWER avatar)
    sets it back true. endScreenCommentsAffordanceRect is only populated once both balloon
    alphas have actually decayed to ~0 (i.e. only when nothing is left visible to tap
    instead), so this can't fire mid-fade or collide with a real balloon tap. Positioned via
    getEndUpperRightAvatarLayout's localY/localSize (NOT boardBottom, which is where the
    balloon itself sits and collides with the word-list card's own "Your Words" header once
    nothing opaque is covering it).
  - The old g.topToggleRect (a hit-region spanning the avatar/board/message row) is gone —
    removed from calculateEndScreenDimensions along with the toggle it drove.
  DELIBERATELY NOT reproduced in the debug mockup (2026-07-20 decision, still holds): this
  handler lives entirely inside the STATE_END-gated production touch path;
  drawBalloonMockupOverlay's touched() branch is a separate early-return block that has
  never called into it. It gets real coverage from any actual 2P match reaching the end
  screen with comments (or the records "historical match" viewer, openHistoricalMatchEndScreen
  — RecordsUI.lua — which also drives the real handleEndScreenTouch/drawEndScreenSpeechBalloons
  path and is the easiest way to QA this without playing a live match).

CLOSE BUTTON (the circle-× top-right, g.closeX/closeY/closeSize, calculateEndScreenDimensions
  in EndScreen.lua): 2026-08-11 — made 1/3 larger (closeSize = 40 * 4/3 ≈ 53.3, was a flat
  40) with the button's UPPER-RIGHT bounding-box corner held fixed at its old screen
  position — it grows down-and-left from there rather than from its center, so it doesn't
  drift further into the corner or off-panel as it scales. The "×" glyph's fontSize
  (closeSize*0.75) and its hit rect (pointInRect using closeSize) both read the same
  variable, so they scale automatically; EndScreenFP.lua's mockup close button reads the
  same layout.closeX/Y/Size and picks up the change for free.

REMATCH BUTTON (occupies layout.playAgainRect, now freed since the composer moved into
the balloon): shown when is2P && complete && assignedOpponent (model.rematch.canOffer).
  offerEndScreenRematch() [EndScreenFP.lua] → force-persists replay settings from
  currentQMatch (so getLastMatchReplaySettings() can't be stale/from a different match)
  → confirmRematchAgainstLastOpponent(onConfirmed) [Main.lua, shared with the menu's "re"
  button — same message/avatar/record wording] → on "heck yeah": sets
  pendingRematchAfterEndScreenExit=true, then disposeEndScreenAndReturnToMenu()
  [EndScreen.lua — extracted from the old × handler, shared by both].

  RACE AVOIDED: startLastMatchReplayFromMenu() (the async GC matchmaking call) is NOT
  fired immediately on confirm. updateSeasonTransition() [ConfettiEffectsEtc.lua]
  unconditionally sets state=STATE_MENU ~0.7s after startSeasonTransition() — if
  matchmaking's enterQMatch() callback landed AFTER that but a naive implementation had
  already forced state=STATE_READY/PLAY, the transition's own completion would stomp it
  back to STATE_MENU underneath the freshly-started match. Fix: pendingRematchAfterEndScreenExit
  is only consumed (calling startLastMatchReplayFromMenu()) INSIDE updateSeasonTransition()
  right after it sets state=STATE_MENU — guaranteeing matchmaking never starts until the
  transition has fully settled. Same guard-flag pattern as the STATE_END transition trap.

GENERIC ALERT IS NOW STATE-INDEPENDENT (was menu-only): showGenericAlert()/drawGenericAlert()
used to only be drawn/hit-tested from inside drawMenu()/handleMenuTouch() (STATE_MENU only)
— calling it from STATE_END silently did nothing. Fixed by moving drawGenericAlert() to
Main.lua draw() (called from both the STATE_MENU branch and the shared tail for other
states) and extracting the touch-eating block into handleGenericAlertTouch() [HaikuMenu.lua],
now called from Main.lua touched() BEFORE state routing (same tier as colorInspectorOverlay/
showInfoOverlay). Required because the rematch confirmation dialog needs to work from the
end screen, not just the menu.
```

| concern | file | function |
|---|---|---|
| comment field mechanics (shared: mockup slots 1/2 + production slot 3) | EndScreenFP.lua | ensureCommentField(), updateCommentField(), enforceCommentFieldLineCap(), positionCommentField() |
| production composer entry points | EndScreenFP.lua | enforceEndScreenCommentDraft(), positionEndScreenCommentField() |
| end-screen rematch button | EndScreenFP.lua | offerEndScreenRematch() |
| rematch confirm dialog (shared) | Main.lua | confirmRematchAgainstLastOpponent() |
| end-screen disposal (shared by × and rematch) | EndScreen.lua | disposeEndScreenAndReturnToMenu() |
| deferred rematch trigger | ConfettiEffectsEtc.lua | updateSeasonTransition() — pendingRematchAfterEndScreenExit |
| generic alert touch (state-independent) | HaikuMenu.lua | handleGenericAlertTouch() |
| balloon visibility toggle (tap above/on balloon) | EndScreen.lua | endScreenHasVisibleBalloons(), handleEndScreenTouch() |

## DevRemote: run Lua on a device from the Mac (DevRemote.lua, tools/dbg.sh, 2026-09-26)
  tools/dbg.sh '<lua>'        push Documents/dbg_cmd.txt ("--id N" first line); app's
                              devRemotePoll() (top of drawFrame, every 0.5s) runs it once and
                              writes print()/return values/errors to Documents/dbg_out.txt
  tools/dbg.sh -f file.lua    same, from a file
  tools/dbg.sh --pull NAME    copy Documents/NAME off the device into ./dbg_pull/
  tools/dbg.sh --shot [name]  screenshot (pymobiledevice3; needs `sudo pymobiledevice3 remote tunneld` running)
  In-app helpers: dbgDump(v[,depth]), dbgTap(x,y) (fake touch via touchedFrame), dbgImage(img,name)
  First poll after launch only records the existing cmd id (stale commands don't re-run).
  DEV_REMOTE_ENABLED = false to disable. DBG_DEVICE env overrides target device id.

## New-UI device pass (2026-09-26, via DevRemote) — fixes
- vs overlay (MatchSelection.lua): titles/"+ New Game"/empty-state text were textMode(CORNER)+
  textAlign(CENTER) → drawn starting AT center. Now _vsTextCentered(). Row hit rects are
  trimmed to the visible list via _vsPushRowRect (a row scrolled under the title was tappable).
- Records (RecordsUI.lua): scroll convention now matches vs list — recordsScrollY ∈ [0,max] =
  content moved UP; rows at listTop + recordsScrollY; drag adds dy; vel = dy/dt. Draw and drag
  had opposite signs since at least 88eebfc, so the list could never scroll down.
- Quick Start (Badges.lua _quickStartInsideAvoidRect): also avoids every menuHitRects button
  (radius*maxScale+8). Still allowed over the full-width board/min-length bands (design call).
- About title (OverlayPanels.lua) had the same CORNER-centering bug.
- Verified OK: momentum decay + clamping (vs, friends, records, about), friend picker (23 GC
  friends, raw UIImage avatars draw fine), vs-button dot, no Lua errors in DEV_LOG_BUFFER.
- Open question: Records shows ChandraPa and sprugman twice each (different ids, same alias).

## Records consolidation + recency sort (opponentRecords.lua / RecordsUI.lua, 2026-09-26)
- consolidateDuplicateOpponentRecords() runs at load (after loadMatchHistory): groups
  opponentRecords by alias; keeps modern "A:"/"G:" id (else newest updatedAt); sums W/L/T;
  keeps newest avatarKey; moves matchHistoryByOpponent entries (oppId rewritten). Idempotent.
  One-time backup of the pre-merge table: readLocalData("OpponentRecords_preConsolidate").
- opponentLastActivity(oppId) = max(rec.updatedAt, newest history endedAt). Records opponents
  list sorts by it (desc, alias tiebreak); recordsMatchesForOpponent sorts in place by endedAt desc.

## Dice look: DieShader.lua drawDie() (2026-09-26)
- drawDie(x, y, w, h, r, fillCol, angleDeg) — center-based like drawRoundedRect. One shared
  mesh + fragment shader (DieS): rounded-rect SDF, dark outline (fill * DIE_EDGE_DARKNESS =
  0.48, width max(DIE_EDGE_WIDTH_MIN, 4.5% of size)), a 1pt lighter hairline just inside it
  (DIE_RIM_*), and a soft white highlight centered toward the upper-right (DIE_HIGHLIGHT_*,
  strength 0.24). angleDeg = rotation the caller already applied via rotate();
  the light is counter-rotated so it stays upper-right on screen for tilted dice.
  Falls back to flat drawRoundedRect if the shader fails to build (prints once).
- Used by every DIE: Board.lua drawBoard, HaikuMenu.lua (menu board preview + min-length dice),
  Helpers.lua drawBoardPreview, RecordsUI.lua drawBoardThumbnailFromTiles.
- Also used for the 5 main-menu buttons (HaikuMenu.lua: solo/vs/replay via drawModeButton +
  the replay button's own draw, plus the circular records/info/debug buttons — same drawDie
  call, r = diameter/2 makes the SDF a circle). Rotating buttons (solo/vs/replay rock; debug/
  records/info don't) pass their own angle so the highlight follows the tilt. Still plain
  drawRoundedRect elsewhere (panels/cards/other buttons) — ask before extending further.
- GOTCHA found while doing this: drawRoundedRect's 4 stroke lines (width 2r, r = 25% of tile)
  cover the ENTIRE tile, so the fillCol argument is never visible — the die always rendered in
  the STROKE color (Color.tileStroke, brown). drawDie call sites therefore pass the old stroke
  color as the die color to keep every die's hue unchanged.
- Simulator workflow: DBG_SIM=<udid> tools/dbg.sh ... works without a phone/tunneld
  (simctl install + launch; dbg.sh reads/writes the sim data container directly).

## Confetti depth-blur: dense sample-grid, not a shader (ConfettiEffectsEtc.lua, 2026-09-27)
drawDepthEmoji's blurAmount>0 path draws a precomputed circular grid of offset text() copies
(_buildBlurKernel: n=2 -> 13 samples, gaussian-weighted, normalized, radius = size*0.22*
blurAmount) instead of a single ring. The old 5-copy ring (STRUCTURE.md history) read as a
hollow "flower" — a ring only samples the blur disc's PERIMETER, leaving the center empty; a
filled 2D grid doesn't have that hole. Verified via DevRemote: baked a sharp vs. blurred
copy of the same emoji side by side into one image and pulled it to inspect pixel-for-pixel.
  TRIED AND REJECTED, TWICE:
  1. A from-scratch render-to-texture two-pass separable gaussian shader (baked once per
     (char, blurAmount), same "bake once, draw scaled" idea as DieShader). Intermittently
     produced fully blank (alpha-0) output for some emoji/timing combinations with no error —
     and an early version (which also keyed the cache by size, needing dozens of distinct
     bakes for one 80-particle burst) froze the app for 90+ seconds, reproduced on BOTH the
     iOS Simulator and a real device.
  2. The user's own proven "Double Choose" panel-blur (downsample via sprite() to a tiny
     image, then a 14-tap shader blur, two passes) — reliable in its actual shipped use (a
     translucent panel blurring an OPAQUE full-screen background behind it). Applied here to
     a small transparent-edged emoji glyph, it produced visible colored fringing/noise
     scattered around the blur. Confirmed via DevRemote (dbgImage of the intermediate) that
     the noise is already present after the PLAIN sprite()-downsample step, before the blur
     shader runs at all, and that noSmooth() makes it WORSE, not better — this is Codea's GPU
     minification of alpha-edged content on a freshly-baked texture, not a bug in either
     shader's math, and not fixable by tuning the blur kernel.
  Two independent render-to-texture techniques both misbehaved on this content in this
  environment — treat "bake a small transient texture, then GPU-minify or shader it" as
  unreliable here generally (not bad luck) before trying a third. The Double Choose blur
  is still good code — worth keeping in mind for a future OPAQUE full-screen blur-behind
  effect (e.g. a frosted panel over the board), just not for individual small glyphs.

## Confetti depth without blur; thumbnail dice; vs-list viewed tracking (2026-09-27)
- ConfettiEffectsEtc.lua: blur removed entirely (see prior entries above — both shader
  attempts and the sample-grid fallback are gone). Depth now reads through continuous
  size+speed variation instead: each particle gets depth=math.random()^1.4 (biased toward
  0/far), size = lerp(CONFETTI_SIZE_MIN, CONFETTI_SIZE_MAX, depth), and vx/vy/vrot all scale
  by a depth-derived speedScale (CONFETTI_FALL_SPEED_MIN/MAX_SCALE) — bigger falls faster,
  a simple parallax cue. Particles are table.sort'd by depth ONCE at spawn (far-to-near);
  table.remove in updateConfetti preserves order, so drawConfetti needs no per-frame sort.
- DieShader.lua: drawDieFlat(x,y,w,h,r,fillCol) — flat variant for small board-preview
  thumbnails (Records + vs list board icons, both via RecordsUI.lua's
  drawBoardThumbnailFromTiles). Same rounded-rect SDF mesh as drawDie, but edgePx forced to
  1 (a real thin border, not scaled to tile size) and hlStrength/rimPx forced to 0 (no
  highlight sheen, no light inner rim) — at thumbnail scale those effects overwhelmed the
  small letters. drawDie itself (real board, menu dice/buttons) is unchanged.
  DIE_EDGE_DARKNESS reverted 0.62 -> 0.48 (one step lighter than the original 0.30, per
  earlier feedback; the following day's "go a step lighter" 0.62 was itself reverted).
- MatchSelection.lua: vsMatchAlreadyViewed now checks a dedicated persisted marker
  (vsViewedMatchIds, set by vsOpenMatchEntry the moment an ended entry is opened) before
  falling back to the old Records-snapshot check. The snapshot check alone could never fire
  for a match GameKit considers ended (tbm._getEndStateFromMatch) where the local player
  never actually submitted a turn (buildEndScreenModel only snapshots when pLocal.didPlay),
  so that match could never clear from the vs list no matter how many times it was opened —
  reported and fixed 2026-09-27.
- MatchSelection.lua: vsLoadFriends sorts vsFriendsEntries by opponentLastActivity (same
  helper Records uses) descending, alias ascending tiebreak; friends never played sort to
  the bottom alphabetically.

## Menu polish: faster button rock, slot-machine dice letters, wind-across flecks (2026-09-27)
- HaikuMenu.lua: solo/vs/replay rock periods shortened ~20% (3.7/4.9/5.5 -> 3.0/4.0/4.4).
- HaikuMenu.lua: menuSpinCycleClock()/menuSpinLetter() — shared slot-machine reveal used by
  BOTH the board preview (Section 2, random per-tile target) and the min-word-length dice
  (Section 3, target = randomMenuDiceWord's real word, unchanged). One shared clock
  (MENU_SPIN_CYCLE=2.6s) keeps both in sync: tiles spin through random letters, then resolve
  left-to-right/index-order over MENU_SPIN_RESOLVE_START..+SPAN, hold for the rest of the
  cycle, then respin. Was: instant swap to a new random target once per whole second, no
  animation. Verified on-device via DevRemote (queried menuSpinCycleClock() + immediately
  screenshotted to correlate exact phase against the rendered tiles).
- SeasonFlecks.lua: particles now enter from one SCREEN edge and drift the full WIDTH before
  exiting the other (direction re-rolled each initFlecks call), instead of spawning in a
  radial "poof" around the season word's center and drifting locally — meant to read as
  snow/leaves/sand/pollen blowing in wind, not an explosion. Fade in/out is now based on
  position along the travel path (near each edge), not particle age; initFlecks seeds the
  pool across the whole path so the band isn't empty-then-filling on first load. Call sites
  changed from initFlecks/updateFlecks(cx, cy, ...) to (bandCy, bandH, ...) — cx no longer
  needed since spawn x is edge-relative, not word-relative.

## Match-ready badge ripple: CPU rings, not a shader (Badges.lua, 2026-09-27)
drawWaterRipple() (Badges.lua) replaces the old evenly-spaced stroked-circle rings (fixed
one-shot burst + a separate static "permanent" ring) with continuously mod-wrapped,
ease-out-fading rings, each drawn as 3 layered strokes (a soft gaussian-ish band instead of
one hard line) — reads as water, not sonar.

A live-shader version (RippleShader.lua) was tried first and reverted. Its math was
confirmed CORRECT in isolation — verified pixel-by-pixel via DevRemote (offscreen renders,
sampling raw pixel colors at expected ring radii) — including finding and fixing one real
bug along the way: a uniform literally named `uTime` is silently ignored by Codea (no
error, shader "compiles", the value just never updates — reads as 0 forever). Renamed to
`uRippleTime`, confirmed fixed via the same pixel-sampling method. Despite that, and despite
using the exact same "persistent mesh+shader, redrawn every frame" pattern DieShader.lua
uses successfully, the app's own long-lived cached copy of the mesh — built once via
_getRippleMesh(), reused every frame — never rendered anything visible once wired into the
real drawQuickStart() call path, even though a byte-for-byte identical shader built fresh
in an isolated test (same session, same process) worked correctly every time. Bisection
(fresh mesh vs cached mesh, offscreen vs on-screen, correct vs incorrect draw-order hooking)
never isolated a single cause. Given TWO other shader attempts this session (confetti's
blur) were also abandoned for reliability problems, this is now a pattern, not one unlucky
shader — treat any NEW shader idea in this codebase as unproven until verified working from
inside the actual call site it will ship in, not just in an isolated DevRemote test, before
writing more than a prototype's worth of code around it.

## RippleShader.lua reinstated: the real badge now uses the shader (2026-09-27)
The standalone RippleDemo.lua proof (a completely independent rebuild of the reverted
RippleShader.lua — own mesh, own shader, own draw call, no connection to quickStart) ran
correctly in the menu's top-right corner across multiple verified frames, confirming the
shader itself works fine when built fresh with no history in the session. That narrowed the
earlier mystery (see "Match-ready badge ripple" above): whatever broke the OLD cached mesh
was specific to that particular build/session, not the shader or the general live-shader
pattern.

RippleDemo.lua has been removed (its job was done) and its proven code promoted back into
RippleShader.lua (drawShaderRipple), now called from the REAL drawQuickStart (Badges.lua) as
the primary ripple, with the CPU version (drawWaterRipple) kept as an automatic fallback if
drawShaderRipple ever returns false (shader unavailable). Verified working through the real,
unforced activation path (a fake actionable vs match, not manually poking quickStart fields)
and over multiple ripple phases via DevRemote screenshots, with no hang over an extended
poll. This is what ships.

## Debug Menu (RipplePicker.lua) — now a "Clear All Matches" panel (2026-10-08)
SHOW_DEBUG_BUTTON (Main.lua) is on and committed (not a temporary toggle — the user wants the
🐛 button reachable for their own use, not just dev verification; flip off before App
Store/TestFlight builds per the "Before an App Store / TestFlight Build" CLAUDE.md checklist).
The 🐛 button (HaikuMenu.lua debugDialog) opens RipplePicker.lua's overlay instead of the
balloon mockup (still reachable — see the comment at that call site).

RipplePicker.lua's ORIGINAL content (SUPERSEDED, 2026-09-27 — kept here for history only, the
code itself is gone): a 6-candidate side-by-side comparison of "droplet hits still water"
entrance animations for the match-ready badge (grow-from-a-point instead of appear-then-
ripple), each variant varying growth easing/duration plus two optional flourishes (pre-impact
flash, edge glow during growth). That comparison is DONE — the winning behavior shipped into
RippleShader.lua's drawShaderRipple (see "Match-ready badge ripple" / "Confetti depth-blur"-
adjacent history above), so the grid, its 6 RIPPLE_PICKER_VARIANTS, the easing-function
helpers, and drawGrowingRipple/drawSoftRing were all deleted outright (not just disabled) once
superseded — kept names/globals that OTHER files still reference (ripplePickerOverlay,
openRipplePickerOverlay, drawRipplePickerOverlay, handleRipplePickerTouch) so HaikuMenu.lua,
Main.lua's touch routing, and Badges.lua's overlay-suppression check (`badgeSuppressed()`
reads ripplePickerOverlay) didn't need to change.

Current content: title "Debug Menu" + one centered "Clear All Matches" button + a status line
beneath it + "Close". drawRipplePickerOverlay()/handleRipplePickerTouch() (RipplePicker.lua) —
panel height now fixed at 320 (was HEIGHT-110, sized for the 6-row grid) since there's only
one control to lay out. clearMatchesBtnRect/closeBtnRect (file-local) hold the frame's hit
rects; clearMatchesStatus is a plain global (survives hot-reload same as ripplePickerOverlay)
so the status line persists across draw frames without re-plumbing.

Tapping Clear All Matches calls tbm:clearAllMatches() (CodeaTurnBasedMatches.lua) and
registers tbm:onMatchesCleared(fn) to flip the status line to "Cleared N matches" once the
count callback fires. Verified LIVE on both the iPad Air (M4) simulator (GC unauthenticated
there — load-matches errors server-side with "local player has not been authenticated",
status sticks on "Clearing matches..." forever in that environment specifically, which is
expected/non-fatal, not a bug) AND on two real GC-authenticated physical devices via
tools/dbg.sh dbgTap (DBG_DEVICE=<coredevice-id>, menuHitRects.debugDialog for the 🐛 button's
coords, then replicating drawRipplePickerOverlay's own panelW/panelH/clampPanelTopToSafeArea
math via a one-off dbg.sh snippet to get the Clear-All-Matches button's exact coords per
device's screen size) — cleared 26 real matches on one device, 16 on the other, both apps
stayed alive afterward with no crash/Lua error. That live run is also what proved
CTBM:_quitThenRemoveMatch's in-progress-match path actually works end to end (see below),
since the simulator can't authenticate to create matches that would exercise it.

CTBM:clearAllMatches() was also changed the same day (CodeaTurnBasedMatches.lua): it used to
  call removeWithCompletionHandler_ on every match unconditionally, but GKTurnBasedMatch.remove
  only succeeds once a match has ENDED for every participant (Apple's own doc note) — any
  match still in progress silently failed to be removed. CTBM:_quitThenRemoveMatch(m, localId)
  now checks _isMatchEnded(m) first; if not ended, it quits the local player out of the match
  before removing — participantQuitInTurnWithOutcome_nextParticipants_turnTimeout_matchData_
  completionHandler_ (building nextParticipants same as _notifyGameCenterOfGameEnd's QUIT
  branch) when m.currentParticipant is the local player, else
  participantQuitOutOfTurnWithOutcome_withCompletionHandler_. Remove is attempted in the quit
  completion handler either way. Confirmed live (see above) against real in-progress matches
  across two accounts — both the in-turn and out-of-turn quit branches got exercised given the
  match counts involved (26 + 16), not just the in-turn path _notifyGameCenterOfGameEnd already
  covered elsewhere.

## Session 2026-10-09/10: freeze fix, callback hand-off, badges, Records, end-screen sync

FROZEN APP (taps ignored, last frame stays) — ROOT CAUSE, proven by console tracebacks:
  While the render thread waits on a bridge call (e.g. reading tbm.currentMatch.matchID),
  LuaKit runs pending Lua callbacks RE-ENTRANTLY with a corrupted stack: it can't even
  invoke them ("attempt to call a string value" / "bad argument #-1 to 'async' ... got
  string"), and the render thread is wedged forever. Trigger was the comment-reminder
  notification (UNUserNotificationCenter answers ~instantly, during endGameRound's GameKit
  calls). Fix: pass nil, not a Lua function, as that completion handler (GameCenter.lua
  scheduleCommentTimeoutNotification, since removed — see MULTIPLAYER_DESIGN.md
  2026-10-19). Verified 3/3 repro rounds. The launch-time permission request
  (requestNotificationPermissions, Main.lua) also passes nil, not an empty function.
  Earlier contributing bug: CTBM:_nsDataToDataTable used objc.NSString:alloc() (LuaKit
  converts the uninitialized placeholder → uncatchable ObjC exception). Now NSMutableData
  copy + increaseLengthBy_(1) + stringWithUTF8String_.

CALLBACK HAND-OFF (GameCenter.lua top; enforced by tests/callback_rule_test.lua):
  handOff(fn, a,b,c,d)   while drawing → deferToDraw (queued, drained by drainDeferredWork()
                         at top of drawFrame); not drawing (backgrounded, push wake) → run now.
  Every objc callback body = only handOff(...). The rule test finds callbacks by the hard
  rule's prefixed params (o__x, oErr, bOk, sName, iCount, fValue) AND named methods on
  objc.delegate(...)/objc.class(...) objects; also forbids objc.async except Main.lua's
  safety-net wrapper (objc.async called during draw/touched → deferToDraw).
  Conversion was mechanical: function(o__a) handOff(function(o__a) <body> end, o__a) end.

FORENSICS: Main.lua draw()/touched() wrapped in xpcall (FATAL → devLog). Heartbeat +
  log buffer → Documents:devlog_live.txt every second (tools/dbg.sh --pull devlog_live.txt;
  works without DevRemote). Codea's own Lua errors go to stdout only: capture with
  `xcrun devicectl device process launch --console --terminate-existing --device <id>
  com.jessewonderclark.quozzyseasons > file` (or the Xcode console).

RULE 8 (no screen ever appears unasked): enterQMatch(q, {background=true}) from
  onReceivingTurn — model/send work only, never sets state, never adopts another match
  while the player is off the menu. onSettingCurrentMatch no longer sets STATE_END.
  Clear All suppresses turn navigation for 20s (tbm.suppressTurnNavigationUntil).

EXCHANGES: makeQMatchFromGK overlays BOTH players' slots from unmerged exchanges on the GK
  match (latestExchangeSlot — sender identified from the payload, never x.sender, which can
  be an uninitialized string). mergeOpponentSlot never regresses (didPlay/commentDecided).
  End screen waiting on the opponent re-reads the match every 8s (pollEndScreenMatch →
  refreshCurrentMatchFromGK, read-only: never swaps tbm.currentMatch or sends).
  New opponent data on an open end screen: deliverOpponentSlots stages it, drawBusyPanel
  ("updating...") shows ENDSCREEN_UPDATE_SIGNAL_SECONDS (1.6s), applyDueEndScreenUpdate
  applies it. drawBusyPanel (Main.lua) = same indicator as match creation ("matching...").

PERSISTENCE: saveProjectData does NOT survive relaunch in the exported app — all relay
  tables + viewed/ack sets use saveLocalData (see XCODE_CODEA.md).

BADGES / LISTS (MatchSelection.lua recomputeVsBadgeFlags):
  "completed" = both scores in (apparent end), not GK's formal end.
  vsListEntries        playable or in progress only; vsHasActionable (vs dot) = a playable match.
  vsHasPlayable        quick-start badge only.
  recordsUnseenEntries completed & not viewed → recordsHasUnseen (records-button badge,
                       cleared by tapping the button: ackRecordsButton / QB_RECORDS_BUTTON_ACK_V1).
  Opponent-row dot     until that row is tapped (recordsTakeUnseenForOpponent marks viewed).
  Match-row dot        shown for that one visit (recordsDetailBadgeIds, cleared on next touch).
  Viewed               explicit only (vsViewedMatchIds; end screen of a complete result marks it).
  Records rows synced from live data for EVERY finished match each list refresh (snapshotFromQMatch).
  Red dots on cards: drawn after clip(), centered on the rounded corner arc (half in/out).
  Menu: info left, records right (MENU_RECORDS_INFO_GAP 0.15), badge radius = vs dot (menuBadgeRadius).

END SCREEN: comments visible on every open (noteEndScreenFrame/noteNotOnEndScreen).
  Tap on the composer balloon is exempt from "any tap hides balloons" (endScreenTapIsOnComposer,
  EndScreen.lua) and marks commentFields[3].focused at once. UITextView props are written only
  on change (re-setting textColor every frame snapped the caret to the end).

AUTH: authenticateHandler only records; CTBM:pollAuth() (from draw) presents the sign-in VC and
  fires the post-auth setup once when localPlayer.authenticated becomes true by any route.
  Untested: signing in later via Settings. Sign-in overlay text tells the player to quit and
  reopen if it still doesn't connect.

TESTS: lua tests/run_tests.lua (216) and lua tests/callback_rule_test.lua — both must pass.
  Suite loads qMatch_qPlayer, GameCenter, opponentRecords, MatchSelection, EndScreen.

OPEN / NOT YET DEVICE-VERIFIED: red-dot placement + three clearing levels; Records late-comment
  sync on device; composer tap on iPad; "updating" indicator on a real incoming update;
  sign-in via Settings. Shared busy indicator has corner-overlap blotches (translucent
  panelBG) and faint white dots on a light panel — pre-existing, now in both uses.

## Screen ripple: pure distortion from the quick-start badge rim (RippleShader.lua, 2026-10-10)
Replaced the old CPU-ring/ring-shader badge ripple. API: startScreenRipple(x,y,startR) / screenRippleActive() /
drawFrameWithRipple(fn). Main.lua draw() wraps drawFrame in it while active: whole frame (incl. background
flecks/confetti/path particles) is rendered into an image (setContext), then drawn on a full-screen mesh whose
fragment shader only offsets texcoords (outward sine wave train, sharp front, amplitude settles to 0). No
color/alpha. Waves are born at radius startR (shader uStartR) and nothing is distorted inside it, so they
spread from the badge rim. Native UIKit views (comment text field) are NOT captured. Image is WIDTH x HEIGHT
points — may look soft on retina.
- Settings: global `rippleTune` (defs `rippleTuneDefs`; rippleTuneNudge/rippleTuneReset). Locked defaults:
  speed 140, wavelen 22, amp 9, trail 25, rim 42, delay 0, duration 0.8. `rippleTune = rippleTune or {}` survives
  hot-reload, so old values persist until "Reset ripple" or relaunch.
- LIVE trigger: updateQuickStart (Badges.lua) fires startScreenRipple(qs.x,qs.y,rippleTune.rim) once per badge
  appearance (qs.rippled flag) after rippleTune.delay; skipped while badgeSuppressed().
- Debug overlay (RipplePicker.lua): -/+ steppers per setting, "Reset ripple", and "Test Ripple" which draws a demo
  badge (drawQuickStartBadgeAt, extracted from drawQuickStart) at screen center ON TOP of the panel and fires the
  ripple from it after the Delay. Each nudge prints the new value.

## Session 2026-10-10 (laptop): end-screen buttons, name handles, season persistence
- End-screen bottom row: layout.againRect + layout.closeRect (EndScreen.lua calculateEndScreenDimensions).
  drawEndScreenButton appends to `endScreenButtons` (reset each frame in drawEndScreenFP); handleEndScreenTouch
  loops it. "Again!" = offerEndScreenRematch (2P, any state incl. waiting/history; same confirm dialog as menu)
  or startEndScreenSoloAgain (solo). Right button = disposeEndScreenAndReturnToMenu, labelled "Send" when a draft exists.
  Hidden only for 2P with no assigned opponent. × button kept. Old endScreen2PButtonRect/endScreenButtonAction gone.
- Balloon name handles: drawBalloonNameHandle (EndScreenFP.lua) on rim upper-left; names from model.commentUI.oppName/localName
  ("You"). Records detail uses the same mini balloons elsewhere, not this renderer, so no handles there.
- Season persists via saveLocalData (saveSeasonIndex, Themes.lua) — saveProjectData does NOT survive relaunch in the
  Xcode export. First launch (no saved value) picks a random season.
- vsOpenMatchEntry keeps the vs overlay up (touches swallowed via vsOpeningSince) until the async match load finishes,
  then closes it on the same frame enterQMatch changes state — no menu flash.
- Quick-start badge cycles QUICK_START_PHRASES (Badges.lua), advancing each hop.
- 2026-10-10 (later): flecks are full-screen, updated/drawn at the top of drawMenu (POOL=390 (= original band density)); board and min-length dice spin on
  independent clocks (menuSpinCycleClock(period, offset); MENU_DICE_SPIN_CYCLE/OFFSET); quick-start badge text no longer rotates;
  end-screen "updating" only fires on a REAL opponent change (opponentSlotWouldChange now treats nil==false; history views don't poll).

## Menu panels + Plate Placement (MenuPanels.lua, 2026-10-10)
- Translucent rounded panels: season-name plate, "board N × N", "min. letters N", "game types". Look chosen in the Menu Panel
  Studio artifact; values live in menuPanelDefaults, overrides persist via saveLocalData(MENU_PANEL_KEY) (menuPanelCfg()).
- Geometry is STUDIO points (390x844 phone, top-left origin, y DOWN) -> mpRect() -> Codea y-up. Sizes/fonts scale by min(W/390,H/844).
- Drawn as meshes with per-vertex alpha (drawRoundedRect double-blends translucent fills). Cached by size+look+colors.
- Layers: drawMenuPanelsLayer("back") right after flecks in drawMenu; ("front") after section 6. Per-panel z: front | behind | plateBehind.
- Season name/haiku are centered on the plate (seasonRect.cx/cy override); seasonRect.nameW/nameH size the NAME to the plate (haiku still
  fits the full band). Plate fades with the name via TextGoPoof_flecksFade() when haikuPlate=="fade".
- Old loose "board 4 x 4" / "minimum length 3" text is drawn only when the matching panel is off.
- Play buttons: menuPanelButtonAdjust() gives x shift / gap / width offsets (0 = the menu's own layout).
- Debug Menu (🐛) > "Plate Placement" closes the debug overlay and opens drawPlatePlacementOverlay (translucent tabbed slider sheet; Copy exports
  the studio paste format; Reset clears overrides; Dock auto-moves away from the panel being tuned). platePlacementOverlay is in badgeSuppressed().

## Daily solo leaderboard (Leaderboard.lua, 2026-10-11)
- GC recurring leaderboard `LEADERBOARD_ID` ("solo_daily_5x5_4": recurring, 24h, high-first). Exists in App Store Connect and confirmed working by the user 2026-10-17. Solo tap -> openSoloChoiceDialog (generic alert: "my settings" / "leaderboard"; tap outside cancels).
- startLeaderboardGame forces boardSize=5/MIN_WORD_LEN=4 WITHOUT persisting (stashes in leaderboardSavedSettings; restoreSettingsAfterLeaderboardGame runs before drawMenu in Main.lua), sets currentQMatch.leaderboardGame.
- endGameRound (solo branch) -> submitLeaderboardScore(score) (GKLeaderboard submitScore, handOff-only completion). showLeaderboard() presents GKGameCenterViewController (initWithLeaderboardID...); unauthenticated -> sign-in overlay (menu only).
- End screen left button reads "leaderboard" (model.leaderboardGame) instead of "Again!"; Records grid bottom row is [Leaderboard | Close] (g.lbBtn in recordsOverlayGeom). Detail mode keeps full-width Back.
- Friends badge (2026-10-11): leaderboardBadgePoll() (menu block, Main.lua) every LB_POLL_INTERVAL=60s: loadFriendPlayers -> GKLeaderboard loadLeaderboardsWithIDs -> loadEntriesForPlayers(friends, today). Keys "id:score" vs persisted seen set (LocalData "LeaderboardSeen"); leaderboardHasUnseen drives a red dot on the menu Records button (drawLeaderboardRecordsBadge) and on Records' Leaderboard button. showLeaderboard() -> markLeaderboardSeen() clears it. Friends badge itself not separately confirmed on device (leaderboard confirmed 2026-10-17).

## Boot cover (QuozzyViewController.swift + Main.lua removeBootCover, 2026-10-11)
- Black gap between LaunchScreen and the first menu frame = the Codea Metal view before Lua setup() finishes. QuozzyViewController now puts a UIImageView (tag 9731, Loading_QuozzySeasons art on the launch-screen cream) over it; drawFrame removes it (keyWindow viewWithTag_(9731) removeFromSuperview, pcall) after 3 menu frames; Swift removes it anyway after 20s. Compile-checked only; not seen on device.

## Ratio-based menu layout (MenuLayout.lua, 2026-10-11) — design for RATIO, not pixels
- computeMenuLayout(W,H,topInset,tiltDeg,hasReplay) / menuLayout(hasReplay) (cached) returns every menu rect (Codea y-up, centre-based). Reference = 390x844 (16e/17 within 1%). drawMenu (HaikuMenu.lua) and MenuPanels.lua both read it; HaikuMenu's old titleRow/boardRow-driven board and season placement and the plates' studio coordinates are gone.
- Anchor = the board: rotated bbox width = 0.724*W (about 3/4 W), bottom at 0.3977*H, right margin 0.02*W; shrinks if the haiku band above it would be < 0.17*H. Board plate = fixed ratio of the bbox (size + offset from bbox centre); min-letters plate = same size, x = 0.688*W, y vs dice row; game-types plate = ratio of board plate, offset from the FIRST play button (clamped on-screen when the replay button shifts it). Season plate = leftover space between the safe-area top and the bbox top (max 0.485*bbox, 0.766 of the space). Plate fonts/line widths scale with L.plateScale = bbox/282.4.
- Rows below the board still stack as MENU_ROWS fractions of H (disclaimer .06, info .07, play .13, dice .14); play buttons size from the play row, gap 0.04*W.
- Plate Placement overlay no longer moves plates (position keys removed from menuPanelCfg); it keeps look settings + a Tilt tab. tests/menu_layout_test.lua checks the reference reproduces the old plate rects and that five phone shapes keep everything on-screen with a >=0.13H season plate.
- Simulators for checking: iPhone SE 3rd gen (iOS 26.4, 16:9, no notch), iPhone 13 mini (notch, 360x780), iPhone 17 (island). iOS 17.5 sims crash in Apple's simulator GL — use 26.x runtimes. Don't boot more than ~3 at once.

## Board reroll — end-screen word-tap replay (Board.lua/BoardSolver.lua/WordLogic.lua/EndScreen.lua, 2026-10-18)
- `finalizeWord()` (WordLogic.lua) now stamps each found word's entry with `path` (a direct copy of `currentPath`, the actual touch path — not DFS-reconstructed) and `rerollK` (currentQMatch.rerollK captured BEFORE this find's own increment, i.e. how many reroll events had already happened when this word was found).
- `computeBoardTilesAtK(seed, n, k)` (Board.lua) replays the board's tiles after reroll events 1..k purely from (seed,n,k) — no q, no stored snapshot. Depends on live `rerollTune.percent` same as `computeRerollPlan`; changing the debug-panel percent between when an event happened and when it's replayed can make the replay diverge from what actually appeared (same caveat `computeRerollPlan` already had).
- `ensureWordPathsForPlayers` (BoardSolver.lua) is now only a fallback for entries missing `.path` (legacy saved matches, dev/test string-fixture words) — resolves each against the board AT THAT ENTRY'S OWN `rerollK` (via `computeBoardTilesAtK`), not the live end-of-match `q.boardTiles`. Cache key is `WORD@k`, not just `WORD` (same word text at two different k's must not collide).
- End-screen tap (`EndScreen.lua` `handleEndScreenTouch`): toggles `endScreenHighlightedTiles`/`endScreenHighlightedN` (the historical board for the tapped word's `rerollK`) alongside the existing `endScreenHighlightedPath`/`Word`. `drawBoardPreview(cx,cy,side,tiles,n)` (Helpers.lua) already accepted explicit tiles/n — no change needed there, just wired the call site at `EndScreen.lua` line ~149 to pass them through (nil when nothing's highlighted = live board, same as before).

## Board reroll: timer removed, Easy/Normal/Hard difficulty (Board.lua/MenuLayout.lua/MenuPanels.lua/HaikuMenu.lua, 2026-10-18)
- The auto-reroll countdown (ticked in `Main.lua` `drawFrame()`, drawn as a shrinking line in `Board.lua` `drawBoard()`, reset in `finalizeWord()`/`startRoundFromCurrentSettings()`) is gone entirely — `rerollCountdown`/`rerollTuneDefs.timerSeconds` no longer exist. The board now rerolls ONLY on word-found (`WordLogic.lua finalizeWord()` → `applyBoardReroll`), never on a timer.
- `rerollTune.percent` (how much of the board changes per reroll event, read by `computeRerollPlan`) is now driven by a 3-way **difficulty** setting instead of being a free-standing debug slider: `REROLL_DIFFICULTY_PERCENT = {easy=10, normal=30, hard=100}` (Board.lua). `rerollDifficulty` (global, persisted key `Q_RerollDifficulty`) + `setRerollDifficulty(level)` (sets `rerollDifficulty` + `rerollTune.percent`, persists both) + `loadRerollDifficulty()` (called from `Main.lua setup()` right after `loadRerollTune()` — re-derives `percent` from the persisted difficulty, so the two can't drift out of sync across a relaunch). The debug panel's "Tiles %" stepper still works for ad-hoc tuning mid-session (max raised 90→100 so "hard" is representable there too); it just gets overwritten by whichever difficulty is active on next load.
- Main-menu UI: `MenuLayout.lua computeMenuLayout()` adds `L.difficultyPlates.{easy,normal,hard}` — 3 equal-width rects spanning `L.boardPlate.w`, centered at the midpoint between `L.boardPlate` and `L.dicePlate` (both cx and cy averaged). `MenuPanels.lua panelSpecs()` adds 3 entries (ids `diffEasy`/`diffNormal`/`diffHard`) reusing the exact same translucent-mesh plate style as the board/dice/game panels (`menuPanelDefaults.showDifficulty`/`zDifficulty`, defaulting on/`"front"`); each carries a `selected` bool (current `rerollDifficulty` match) and a `hitKey`. `drawMenuPanelsLayer` dims non-selected buttons to 55% alpha (`sp.selected == false`) as the only "which one is active" visual — this is the first persistent one-of-N selection indicator in the menu-panel system (board size / min word length are tap-to-cycle single-value plates, never show sibling options at once). Hit rects are written into `menuHitRects` during the `"front"` pass (after `HaikuMenu.lua drawMenu()`'s `menuHitRects = {}` reset, so timing is safe); `handleMenuTouch`'s action switch (`HaikuMenu.lua`) calls `setRerollDifficulty("easy"|"normal"|"hard")` on tap.

## Simulator GameKit-auth hang (discovered 2026-10-18)
- A freshly-installed Debug build can hang in `setup()` before ever reaching `STATE_MENU` on some simulators — `drawFrame()` (and everything in it, incl. `devRemotePoll()`) never runs even once, no crash, no log output after the SOWPODS-load lines. Seen on an iPhone 17 (iOS 26.4) sim with no Game Center/iCloud account signed in. Separate from the iOS-17.5 GL-crash issue above (that one at least renders). Not yet root-caused; likely `GKLocalPlayer.local.authenticateHandler` never calling back. Workaround: use a real device or a simulator with an Apple ID already signed in, and check `xcrun simctl spawn <udid> launchctl list | grep quozzy` + `log show --predicate 'process == "Quozzy"'` early to catch this before burning time on DevRemote retries.

## Home-screen badge + banner notifications scoped to "unplayed match only" (2026-10-19, revised 2026-10-20)
- OS app-icon badge: one setter, `setHomeScreenBadgeCount` (Main.lua, global, sets `applicationIconBadgeNumber`), one caller, `recomputeVsBadgeFlags` (MatchSelection.lua) — the count of vs entries I haven't played (`computeVsEntryFlags`'s `playable`: not ended and not `localDidPlay`). Only re-set when the count changes (`vsLastHomeBadgeCount`). Runs on every vs-list refresh (auth/receivingTurn/turnEnded/settingCurrentMatch/exchangeReceived/foreground/menu) and right after I finish a round (`vsNoteLocalRoundFinished`). `refreshVsMatchesList` re-runs once if called mid-load (`vsListRefreshQueued`) instead of dropping the call. The old turn-holder counter `refreshHomeScreenBadgeFromGCMatches` is deleted: the invitee now holds the turn after playing, so "my turn" ≠ "unplayed". (Its `exchangeReceived` call in GameCenter.lua never fired anyway — it was a guarded call to a `local function` in Main.lua, i.e. nil from GameCenter.lua.) Nothing else (opponent comments, unseen results, friend activity — in-app red dots only, see `Badges.lua`/`MatchSelection.lua`/`opponentRecords.lua`/`Leaderboard.lua`) feeds the OS badge.
- Two banner-notification mechanisms were removed entirely (not disabled) because both fired for "nudge someone about an undecided comment," never "an unplayed match arrived": (1) `scheduleCommentTimeoutNotification`/`cancelCommentTimeoutNotification` (GameCenter.lua, a local `UNUserNotificationCenter addNotificationRequest` nudging the LOCAL player about their own undecided comment, called from `endGameRound`); (2) the whole `sendReminderToParticipants` chain — `maybeSendReminderForCurrentMatch`/`computeReminderDue`/`noteOpponentFinishedIfNew` (GameCenter.lua/qMatch_qPlayer.lua) and `CTBM:sendReminderWithMessage` (CodeaTurnBasedMatches.lua), a GameKit push nudging the OPPONENT once they'd played but sat on a comment past the window. See MULTIPLAYER_DESIGN.md "Reminder/comment-timeout-notification system removed (2026-10-19)" for the full history/rationale. `commentWindowStartedAt`/`applyCommentTimeoutIfExpired`/`COMMENT_WINDOW_SECONDS` (the separate "auto-lock a blank comment after 24h" mechanism, no notification involved) are UNCHANGED.
- Only the handshake passes the turn (2026-10-20). `computeNextOwedAction` returns score/comment `via="save"` (I hold the turn → `CTBM:saveTurnWithDataTable`, matchData written in place, turn stays) or `via="exchange"` (I don't). So the invitee holds the turn for the rest of the match and always finalizes. `__gcMessage`/`GKTurnBasedMatch.message` is gone. Old-build queued `via="turn"` score/comment entries are converted in `attemptPendingLegSend`. Exchange message keys `XCHG_UPDATE`/`XCHG_REPLY` map to empty text in `Quozzy/en.lproj/Localizable.strings` (added to the Xcode project as a variant group) so exchanges don't banner. Design + what's still unverified on device: MULTIPLAYER_DESIGN.md "Only the handshake passes the turn (2026-10-20)".

## Banner-free send path (2026-10-31)
- Full ledger of what banners whom: XCODE_CODEA.md "Banner ledger". Rules the code now follows: handshake turn pass = the ONE new-game banner (text = `GAME_INVITE_MESSAGE` set as `request.inviteMessage` at all 3 `GKMatchRequest` sites: CTBM:findOrMakeMatch, vsStartNewMatchWithFriend, Main.lua rematch); holder saves are silent; exchanges use `CTBM.EXCHANGE_TIMEOUT_NONE` (0) so no expiry banner; **nothing replies to an exchange** (`replyToActiveExchanges` is deleted; `onExchangeDataReceived` and `refreshCurrentMatchFromGK` just apply the payload). The opponent's unmerged exchange slot is read back by `makeQMatchFromGK` via `latestExchangeSlot` (payload-identified; never read `exchange.sender` — crashes the render thread).
- The exchange message key is shown verbatim as the banner text (Game Center does NOT look it up in Localizable.strings), so `CTBM.EXCHANGE_MESSAGE` is a plain sentence. Source guards in tests/run_tests.lua ("source guard: ...") pin timeout 0, no replies, invite messages, and the sentence-key. Confirmed on iPad 2026-11-01: invite banner and "Vivaldi-ku: Your opponent has finished their round."
- Transition: an older-build creator's exchange (7-day timeout) never gets a reply from new builds, so that creator gets one "An action was completed" banner a week later.
- Quit/clear-all (`_quitThenRemoveMatch`, which passes the turn to the opponent on an in-turn quit and so would banner them) is NOT player-reachable: only the 🐛 Debug Menu (`SHOW_DEBUG_BUTTON`, off in shipped builds) and a Codea-editor parameter call it; `CTBM:localPlayerQuit` has no callers; the in-round quit button just ends the round (`endGameRound`). If a real "forfeit/delete match" feature is ever added it will banner the opponent unless redesigned.

## Comment prompt + single result send (2026-11-01)
- vs games: after my round, `drawEndScreen` (EndScreen.lua) shows `drawCommentPrompt()` (EndScreenFP.lua) instead of the end screen while `commentPromptActive()` = vs match, `me.didPlay` and not `me.commentDecided`. Dimmed board + "You found N words!" + "Do you want to comment on the board?" → Yes (native UITextView in `commentFields[4]`, Send/Back) or No. Resolves via `decideCommentFromPrompt(text)` → `decideComment`. Touches: `handleEndScreenTouch` defers to `handleCommentPromptTouch` while active; the × button isn't drawn, so the decision can't be skipped.
- The decision is match state, not UI state: kill the app mid-prompt and it comes back on reopen (the finished-awaiting-decision snapshot keeps the result). If the 24 h `applyCommentTimeoutIfExpired` window lapses, a blank decision is locked and the result sends on next launch.
- `computeNextOwedAction` now owes ONE `{kind="result"}` leg (score + comment together) only once `commentDecided`; nothing is owed between "round over" and "decided". Replaces the separate score/comment legs: those were two exchanges for the non-holder, and every exchange banners the other player. `endGameRound`'s `attemptLegSend` is therefore a no-op for vs now. `onLegSendSucceeded` marks scoreSent AND commentSent.
- The old end-screen composer (slot 3, `shouldShowFinalCommentComposer`, `commitEndScreenCommentAndExit`) is unreachable for new rounds (the prompt decides first) but still in the file for matches an older build left undecided; remove once those age out.
- `drawRoundedRect` paints most of its body with the STROKE colour and shows seams for any alpha: use opaque colours with stroke == fill.
- Known gap: after a relaunch the dimmed board behind the prompt is empty (the `board` global isn't rebuilt for an already-played match; `pcall(drawBoard)` just draws nothing).
- Invites must be accepted (2026-11-01): GameKit holds the creator's exchange back from a participant in "invited" status (no data, no banner). `CTBM:acceptInviteIfNeeded(match)` (called from `_setCurrentMatch` and the vs-list refresh loop in MatchSelection.lua) accepts, once per match per launch. Verified on iPad: status 1 → 4 unprompted, and the simulator's result then arrived with exactly one banner.

## Seeded RNG bias fix + Menu Letters tuning (2026-11-01)
- `seededValue` (Board.lua) was purely LINEAR (Lehmer steps only): salts hashing to neighbouring integers ("rerollPos:2".."rerollPos:9") gave near-identical values, so `seededShuffle` picked low indices — the BOTTOM ROW (row 1 = idx 1..n is drawn lowest) — for 63-78% of rerolls at 30% (full bottom row on 28-50% of ticks), in games AND the menu preview. Fixed with `seededMix` (x * half-swapped x mod 2^31-1 via doubles-safe `seededMulMod`, 2 rounds) after each input. Test "every tile changes about equally often" pins it. This changes every seed's initial board and reroll sequence: players on pre-fix builds get different rerolls (and end-screen replays of old-build words) than post-fix builds for the same match. Handshake boardTiles are transmitted, so the initial board itself stays shared.
- `menuFlipTune`/`menuFlipTuneDefs` (HaikuMenu.lua, persisted `Q_MenuFlipTune`, loaded in setup after `loadRerollTune`; first load copies the game's rerollTune effect values): the menu's changing letters, separate from the game's `rerollTune`. Board tab: interval, stagger (per-tile random delay, old letter held until then), percent (0 = difficulty's), grow/fade sec, peak/end scale, letter size, own color RGB/opacity (off = `Color.menuChangeAccent`/cyan). Dice tab: replaces the old MENU_SPIN_*/MENU_DICE_SPIN_CYCLE constants (diceCycle, flipSeconds, resolveAt, resolveSpan, diceLetter).
- Board preview ticks from `menuPreviewNextTick` (a timer), not ElapsedTime/period — changing the period that way would push the tick index backwards and stall the board. `drawRerollLetterOverlay(..., tune)` takes an optional tune table (endScale).
- Overlay: Debug Menu > "Menu Letters" → `drawMenuFlipTuneOverlay`/`handleMenuFlipTuneTouch` (RipplePicker.lua), a bottom sheet with no dimming so the board stays visible. SHOW_DEBUG_BUTTON was turned back off for TestFlight build 14. Verified on iPhone XR.

## Letterquake rebrand — mockup only, no Lua yet (2026-11-29/30)
- New name Letterquake; haiku + seasonal themes are to be dropped; fault-line/quake visual identity. Full spec, palette, fonts, quake timings, tap behavior and open items: `LETTERQUAKE.md`. Runnable mockup: `mockups/letterquake.html` (source of truth for geometry/behavior), sketch: `mockups/letterquake-sketch.png`.
- Mockup's letter-change rules deliberately mirror the game: percent of tiles per difficulty (Board.lua `REROLL_DIFFICULTY_PERCENT`), board-size tap cycle 4/5/6 and `MIN_WORD_LEN` cycle 3-6 (HaikuMenu.lua ~1335-1348), yellow change accent (`menuFlipTune` red/green/blue defaults 255/200/40).

## CloudKit spike (2026-12-01)
- Container `iCloud.com.jessewonderclark.letterquake` (entitlements: `Quozzy.entitlements` Debug, `QuozzyRelease.entitlements` Release). Harness `tools/ck_spike.lua` (`CK.status/write/read/query/dump`, load with `tools/dbg.sh -f`). Verified on iPad + XR: account status 1; a public-DB record written on one device is fetched by record name on the other ~2 s later.
- `CK.query()` fails until the `recordName` (or any queried field) has a Queryable index in the CloudKit Dashboard; fetch-by-recordName needs none. Schema lives in Development until deployed to Production (required before TestFlight).
- Not tested: silent pushes / CKQuerySubscription (decided to rely on fetch-on-open first).

## CloudKit result store (2026-12-01, score-first 2026-12-02) — WORKING, enabled (Swift class + Lua poll)
- **Design (score-first, 2026-12-02):** each player's slot (score, words, comment, `commentWindowStartedAt`; only `scoreSent`/`commentSent` stripped) is a public-DB record `R-<match>-<player>` (type `MatchResult`: matchID/playerID/payload/updatedAt) in container `iCloud.com.jessewonderclark.letterquake`. Written the instant the round ends (score, `commentDecided=false`) and REWRITTEN once the comment is decided -- possibly after GameKit ended the match, so CloudKit (and each device's persisted copy) is the only home of a late comment. The turn holder ends the GameKit match as soon as BOTH SCORES are in (`endMatchInTurn` banners the other player "The game is over."). The waiting device keeps fetching until the opponent's comment is decided or 24 h (COMMENT_WINDOW_SECONDS) after their `commentWindowStartedAt` (`ResultStore.awaitingResult`; falls back to q.lastUpdated). Timeout and decline look the same (blank + decided). No pushes/subscriptions.
- **Swift:** `Quozzy/QuozzyCloud.swift` (`QZCloud`, the `TGCloud` pattern from TerminalGang's `CloudArt.swift`; added to project.pbxproj by hand, ids `E4C10D0B2FD0000100C1A001/2`): `resultSend_player_payload_` (overwrites: `modifyRecords` savePolicy `.allKeys`), `resultFetch_player_`, `resultDelete_player_` (unknownItem counts as deleted), and the zero-arg `poll` (JSON event array; a zero-arg method must return a value). It NEVER calls Lua. Events: saved(payload) / result / missing / deleted / error(op, signIn).
- **Lua:** `ResultStore.lua` calls those methods and `ResultStore.pump()` (last thing in `draw()`, every 15 frames) reads `objc.QZCloud.poll` -> `handleEvent`, and runs `cleanup` hourly (first after 20 s). `RS.cache` (key `match|player` -> raw/slot/at/mine/gone) is PERSISTED in `saveLocalData("RS_Records")` (copies dropped after 90 days): opponent copies keep late comments across relaunches; `mine` entries are the cleanup ledger and the forward-only guard. `put` compares slots by CONTENT (`sameResult`: json.encode key order isn't fixed, raw strings of one slot differ), never writes a slot behind the saved one (`isBehind`), never re-publishes a deleted record, and allows one save per record at a time (a newer slot waits in `putQueued`). `isPublished` = the confirmed save is at least as far along. `cleanup` deletes my records 30 days (`KEEP_SECONDS`) after their last save, 5 per pass. `fetch` is throttled 6 s/record. No QZCloud (Codea editor, tests) = no-op.
- **Wiring:** `computeNextOwedAction` (qMatch_qPlayer.lua): finalize if I hold the turn and BOTH `didPlay` (comments irrelevant); else `score` once `didPlay` and not `scoreSent`; else `comment` once `commentDecided` and not `commentSent`; via `save` (holder, silent in-place GameKit write) or `exchange` (= CloudKit only for the non-holder; a real GameKit exchange only when `ResultStore.canPublish()` is false). `publishMyResult(q)` from the top of `attemptLegSend` and the vs-list loop (open matches) whenever `didPlay`. Send payloads freeze COPIES of the slots, and `onLegSendSucceeded(matchId, sentPending)` marks only what the sent payload carried, keeps a newer entry that replaced it, then calls `attemptLegSend` again (the comment decided while the score was in flight). `fetchOpponentResult` from `enterQMatch_inner`, `refreshCurrentMatchFromGK` (the 8 s end-screen poll, `pollEndScreenMatch`, now gated on `awaitingResult`) and the vs-list loop for EVERY match still `awaitingResult` -- ended and viewed ones too (skips ended matches the opponent never played). A changed record -> `applyResultStoreSlot` -> `deliverOpponentSlots`: staged behind the "updated" signal only while the results are on screen; merged at once while the comment prompt covers them; `applyDueEndScreenUpdate` and `applyResultStoreSlot` call `attemptLegSend` for the holder so the finalize fires. The comment prompt (`commentPromptActive`, `currentFinalCommentPhase`) is shown after the match ended; only `source=="history"` (Records reconstruction) hides it. `makeQMatchFromGK` overlays the cached opponent slot AND my own confirmed slot (marked sent) when newer, and prunes `finishedAwaitingDecisionByMatchId` once CloudKit holds my decided comment.
- **Verified on device 2026-12-02 (score-first, scripted via dbg.sh, iPad=Gnostic Pan holder, XR=GameySonata creator):** (A) XR played, left the comment prompt (score in CloudKit, nothing queued); iPad played -> match ENDED at its round end (GK status 2) with the iPad's prompt still up; iPad commented after the end; XR app killed+relaunched -> still had both records (persisted), showed the iPad's comment, still offered its own prompt; XR commented late; the iPad's end-screen poll picked it up in <15 s; Records on both show both comments. (B) iPad played first and sat on its prompt; XR played; the iPad merged the XR's score and ended the match within 20 s from the prompt; XR declined ("no comment" arrived as blank+decided), iPad's comment reached the XR. Simulator (Gnostic Pan): save, overwrite, fetch-back and 30-day cleanup delete against the real container. Earlier (2026-12-01): cold-start both directions, 60 s soak.
- **WHY NOT LUA CALLBACKS (do not retry):** every attempt that gave CloudKit a Lua completion handler crashed the app within seconds of normal play: SIGSEGV on the render thread (`com.twolivesleft.codea.threadedgcdqueue`) in LuaKit (`luaG_typeerror`/`luaE_checkcstack`), seen on both iPadOS 26.6.1 and iOS 18.7.11 (NOT an iOS 27 issue; an earlier note said so wrongly), from `__luafunc_getproperty_block_invoke` -- a callback delivered while the render thread is inside an `objc.getproperty` hop (e.g. `lp.authenticated` in `gcIsAuthenticated`, polled by `leaderboardBadgePoll` ~every 12 s) runs re-entrantly on a corrupted Lua stack. Console symptom: `error: attempt to call a boolean/nil value` from `objc.getproperty`. Standalone dbg.sh-driven calls (quiet frames) always worked, which hides it. Also: callback PARAMETER NAMES MUST NOT CONTAIN DIGITS (`o__err2` never fires); don't set a block *property* (`CKModifyRecordsOperation.modifyRecordsCompletionBlock`). Crash logs: `xcrun devicectl device info files --device <id> --domain-type systemCrashLogs`, then `device copy from ... --source <name>.ips --destination <file>.ips`.
- **Isolated repro:** `~/Documents/Xcode/CrashRepro` (Xcode export + `CrashRepro.codea`, README.md): the old Lua-callback `ResultStore` plus a per-frame `GKLocalPlayer.authenticated` read. Intermittent (about 1 launch in 3 within 25 s on iPad; with the container not linked to its App ID every request fails with 'Invalid bundle ID for container'). The same stress run inside the Codea app (Legacy and Modern) never crashed; the exported runtime ignores `Runtime Type=modern`.
- **Schema (2026-12-02):** Development is now exactly `MatchResult` (matchID STRING QUERYABLE, playerID STRING QUERYABLE, payload STRING no index, updatedAt **DOUBLE** QUERYABLE SORTABLE -- CloudKit's JIT schema made it a Double although Swift sends an Int; works; `___recordID` QUERYABLE for Console/cktool browsing) + `Users`; the `SpikeResult` type from `tools/ck_spike.lua` was removed so it never reaches Production (Production types can't be deleted). Done with `cktool import-schema` (a management token is saved on the laptop: `cktool save-token --type management`). Check with `xcrun cktool export-schema --team-id 9JKF54FFAZ --container-id iCloud.com.jessewonderclark.letterquake --environment development|production`. DEPLOYED to Production 2026-12-02; Production == Development (verified by export). Strays, both permanent (CloudKit can't delete containers or Production record types) and unused by the app: container `iCloud.jessewonderclark.letterquake` (no `.com`, only `Users`) and a hand-made `MatchResult` (updatedAt INT64) in Production of `iCloud.com.jessewonderclark.analytics`. Ignore both.
- **Still to do:** reset Development data once nothing needs the test records. Not done: no-iCloud UI (`ResultStore.needsSignIn`), real-hands test of the comment prompt keyboard, checking the "The game is over." banner now arrives when the second score lands (needs Jesse reading the screen). Players can't quit matches (quit calls are dev-menu only); a killed app tells GameKit nothing, so if the rage-quitter is the turn holder the GameKit match stays open until they relaunch (the opponent's screen is still correct via CloudKit). Simulator: iPhone 16e (iOS 18.6, 0EF8AE50-8899-40DD-A77E-359C06732886), signed in as Gnostic Pan; Xcode 27.2 has no Simulator.app -- open `/Applications/Xcode.app/Contents/Applications/DeviceHub.app`. The iPad and XR run a DEV_REMOTE test build: rebuild from the repo before TestFlight.
- **Open:** payloads are readable by anyone who can guess a record name (matchID+playerID; TerminalGang accepted this too). The holder's in-place `save` is silent; the only GameKit exchange left is the fallback when `ResultStore.canPublish()` is false (Codea editor, tests).
