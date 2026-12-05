import { test, expect } from './fixtures.js';

// The handicap a golfer sees at round setup is the handicap the round is played off. It was not:
// the scorecard converted the saved number again, and on a nine-hole round added about 36 strokes
// (issue #11, found by the AI golfers' first round — 21 and 11 at setup became 60 and 49).
//
// Fixtures: Test Links, White tees, slope 121, rating 70.1, par 72.
//   Pat Par    has a computed index of 12.4   -> 12.4 x 121/113 + (70.1 - 72) = 11
//   Sandy Trap has no index, saved handicap 21 -> 21 x 121/113 + (70.1 - 72)   = 21

const selectWithPlaceholder = (page, placeholder) =>
  page.locator('select').filter({ has: page.locator('option', { hasText: placeholder }) });

const selectLabelled = (page, label) =>
  page.locator('div').filter({ has: page.locator(`label:text-is("${label}")`) }).last().locator('select');

async function setUp(page, { holes, playOffLow, scoring = 'net', allowancePct }) {
  await page.goto('/');
  await selectWithPlaceholder(page, 'Select Course').selectOption({ label: 'Test Links' });
  await selectLabelled(page, 'Holes').selectOption(String(holes));
  await selectWithPlaceholder(page, 'Select Game Type').selectOption('stableford');
  await selectWithPlaceholder(page, 'Play Mode').selectOption('singles');
  await selectWithPlaceholder(page, 'Scoring Mode').selectOption(scoring);
  // Play Off Low and HCP% are only offered in a net round.
  if (scoring === 'net') {
    const offLow = page.getByLabel(/Play Off Low/);
    if ((await offLow.isChecked()) !== playOffLow) await offLow.click();
    if (allowancePct) await selectWithPlaceholder(page, 'HCP%').selectOption(String(allowancePct));
  }

  await page.getByRole('button', { name: 'Start Round' }).click();
  await expect(page.getByRole('heading', { name: '2. Assign Players' })).toBeVisible();

  for (const name of ['Pat Par', 'Sandy Trap']) {
    await page.getByRole('button', { name: '-- Select Player --' }).first().click();
    await page.getByTestId('player-list').getByText(name, { exact: true }).click();
    await expect(page.getByRole('button', { name })).toBeVisible();
  }
}

const startScoring = async (page) => {
  await page.getByRole('button', { name: 'Start Round' }).click();
  await expect(page.locator('#score-1-0')).toBeVisible();
};

test.describe('handicaps from setup to scorecard', () => {
  test('setup says where each number came from', async ({ page }) => {
    await setUp(page, { holes: 18, playOffLow: false });

    await expect(page.getByText('computed 11')).toBeVisible();
    await expect(page.getByText('course handicap 21 from saved handicap 21')).toBeVisible();
  });

  test('an 18-hole scorecard plays off the numbers shown at setup', async ({ page }) => {
    await setUp(page, { holes: 18, playOffLow: false });
    await startScoring(page);

    await expect(page.getByText('HCP: 11', { exact: true })).toBeVisible();
    await expect(page.getByText('HCP: 21', { exact: true })).toBeVisible();
  });

  test('a nine-hole scorecard plays off the same numbers, not 36 strokes more', async ({ page }) => {
    await setUp(page, { holes: 9, playOffLow: false });
    await startScoring(page);

    await expect(page.getByText('HCP: 11', { exact: true })).toBeVisible();
    await expect(page.getByText('HCP: 21', { exact: true })).toBeVisible();
  });

  test('playing off the low handicap leaves the gap between the two', async ({ page }) => {
    await setUp(page, { holes: 18, playOffLow: true });
    await startScoring(page);

    await expect(page.getByText('HCP: 0', { exact: true })).toBeVisible();
    await expect(page.getByText('HCP: 10', { exact: true })).toBeVisible();
  });

  // The scorecard's HCP is the allowance-adjusted number, same as setup's "computed" figure x90%
  // rounded - but under the same plain "HCP" label, with nothing saying it was cut (issue #79,
  // found by Mulligan). Label it with the percentage so it doesn't look like the number changed.
  test('a round cut to an allowance says so next to the handicap', async ({ page }) => {
    await setUp(page, { holes: 18, playOffLow: false, allowancePct: 90 });
    await startScoring(page);

    await expect(page.getByText('HCP: 10 (90%)', { exact: true })).toBeVisible();
    await expect(page.getByText('HCP: 19 (90%)', { exact: true })).toBeVisible();
  });

  // The only on-screen marker that a player receives a stroke on a hole was a bare 4x4px dot with
  // no label - easy to miss at a glance on a phone (issue #99, found by Hazard). It's bigger now and
  // carries an aria-label a screen reader (or a test) can check for, instead of just a pixel count.
  test('a hole where a player receives a stroke marks it with a labelled, visible dot', async ({ page }) => {
    await setUp(page, { holes: 18, playOffLow: false });
    await startScoring(page);

    // Hole 1 has stroke index 7, so both Pat Par (course handicap 11) and Sandy Trap (21) get a
    // single stroke there.
    const patDot = page.locator('#score-1-0').locator('xpath=..').getByLabel('Receives 1 handicap stroke on this hole');
    await expect(patDot).toBeAttached();
    const box = await patDot.boundingBox();
    expect(box.width).toBeGreaterThanOrEqual(8);
    expect(box.height).toBeGreaterThanOrEqual(8);

    // Hole 4 has stroke index 1, so Sandy Trap (21) gets two strokes there.
    const sandyTwoStrokes = page.locator('#score-4-1').locator('xpath=..').getByLabel('Receives 2 handicap strokes on this hole');
    await expect(sandyTwoStrokes).toBeAttached();
  });
});

// A gross round saved everyone's handicap as 0 - right for the games, which give no strokes - and
// banking capped every hole at net double bogey from that 0, so each gross round was banked as if
// everyone were scratch. The course handicap shown at setup is now saved alongside, for banking.
test('a gross round still saves each course handicap, for banking', async ({ page }) => {
  await setUp(page, { holes: 18, scoring: 'gross' });

  const saved = page.waitForRequest((req) =>
    req.method() === 'POST' && new URL(req.url()).pathname === '/rest/v1/players');
  await startScoring(page);
  const rows = (await saved).postDataJSON();

  expect(rows.map(({ player_name, handicap, course_handicap }) => ({ player_name, handicap, course_handicap })))
    .toEqual([
      { player_name: 'Pat Par', handicap: 0, course_handicap: 11 },
      { player_name: 'Sandy Trap', handicap: 0, course_handicap: 21 },
    ]);
  // ...and the games still play it gross.
  await expect(page.getByText(/HCP: [1-9]/)).toHaveCount(0);
});
