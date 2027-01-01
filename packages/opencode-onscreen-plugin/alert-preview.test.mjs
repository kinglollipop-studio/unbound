import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import { test } from "node:test"
import { cleanAlertParts, cleanAlertText } from "./alert-preview.mjs"

test("the two standalone packages ship the same alert preview sanitizer", async () => {
  const here = new URL("./alert-preview.mjs", import.meta.url)
  const role = new URL("../unbound-role-selector/alert-preview.mjs", import.meta.url)
  assert.deepEqual(await readFile(here), await readFile(role))
})

const button = '<quick_action label="Review > Send" kind="task">Review it</quick_action>'

for (const [name, input, expected] of [
  ["quiet wrapper containing a fence", "<quiet>Deploy failed:\n```\nexit 1\n```\nRenew the key.</quiet>", "Deploy failed:\n```\nexit 1\n```\nRenew the key."],
  ["unclosed quiet wrapper", "<quiet>The deploy failed; renew the key.", "The deploy failed; renew the key."],
  ["prose after a button", button + " The key expired; renew it today.", "The key expired; renew it today."],
  ["literal closing tag after prose", "Close it with </quiet>", "Close it with </quiet>"],
  ["button at the end of prose", "Done. " + button, "Done."],
  ["button inside a bullet with prose", "- " + button + " Review the outstanding work.", "- Review the outstanding work."],
  ["button-only bullet", "Done.\n- " + button, "Done."],
  ["two buttons on a prose line", "Before " + button + " between " + button + " after.", "Before between after."],
  ["prose after an unclosed button opener", '<quick_action label="Inspect">The key expired.', "The key expired."],
  ["prose and quoted controls on one line", "Literal `<quick_action>` example. " + button, "Literal `<quick_action>` example."],
  ["a literal quiet example followed by a real button", "Example:\n<quiet>No update.</quiet> " + button, "Example:\n<quiet>No update.</quiet>"],
  ["prose inside a clipped tail", "…Use the fallback.</quick_action> Retry in an hour.", "…Use the fallback. Retry in an hour."],
  ["prose between mismatched delimiters", '<quick_action label="Inspect">\nThe backup failed; restore now.\n</quick_act> Retry.',
    "The backup failed; restore now.\nRetry."],
  ["literal code spanning several lines", "Copy the example `open\n<quick_action>Keep the steps</quick_action>\nclose`.",
    "Copy the example `open\n<quick_action>Keep the steps</quick_action>\nclose`."],
  ["quiet control starting a new sentence", "Backup failed. <quiet>Still failing.</quiet> Retry.", "Backup failed. Still failing. Retry."],
  ["action opener with multiline attributes", 'The backup failed.\n<quick_action\n label="Restore"\n kind="task">Restore it</quick_action>\nRetry.',
    "The backup failed.\nRetry."],
  ["prose before a closing name with attributes", '<quick_action label="Inspect">Restore it now.</quick_action reason="missing"> Retry.',
    "Restore it now. Retry."],
  ["a literal ellipsis before a real button", "`…` " + button, "`…`"],
  ["literal action in an HTML example", `<pre>\n${button}\n</pre>\n\n<blockquote>${button}</blockquote>`,
    `<pre>\n${button}\n</pre>\n\n<blockquote>${button}</blockquote>`],
  ["literal action in a list fence", "- ```xml\n   " + button + "\n   ```\n\nDone.", "- ```xml\n   " + button + "\n   ```\n\nDone."],
]) {
  test(`preview cleanup preserves ${name}`, () => {
    assert.equal(cleanAlertText(input, { hideCanonical: true }).trim(), expected)
  })
}

test("adjacent native text parts can split a control's name, attributes, or closing tag", () => {
  const text = (value) => ({ type: "text", text: value })
  assert.equal(cleanAlertParts([
    text("An update."), text('<quick_act'), text('ion label="Review'), text(' > Send">Check this</quick_'),
    text("action> Real last words."),
  ], { hideCanonical: true }), "An update.\nReal last words.")
  assert.equal(cleanAlertParts([
    text("First sentence."), text("Other sentence."),
  ], { hideCanonical: true }), "First sentence.\nOther sentence.")
  assert.equal(cleanAlertParts([
    text('See <quick_action label="example'), text('">Restore it now.'), text("See </quick_action> in appendix."),
  ], { hideCanonical: true }), "See Restore it now.\nSee in appendix.")
})
