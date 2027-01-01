// Keeps entered values out of what tools return to the model.
import { shared } from "./shared.mjs"

const { forms } = shared
const hidden = "[hidden]"
const shortest = 4

const encodings = (value) => {
  const bytes = Buffer.from(value)
  return [
    value,
    JSON.stringify(value).slice(1, -1),
    encodeURIComponent(value),
    new URLSearchParams({ v: value }).toString().slice(2),
    value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;"),
    bytes.toString("base64").replace(/=+$/, ""),
    bytes.toString("base64url"),
    bytes.toString("hex"),
  ]
}

/** Codes are used once, so they are dropped after `keepFor` milliseconds. */
export function hide(value, keepFor) {
  if (value.length < shortest) return
  forms.set(value, encodings(value))
  if (keepFor) setTimeout(() => forms.delete(value), keepFor).unref()
}

const known = () => [...new Set([...forms.values()].flat())].sort((a, b) => b.length - a.length)

const attached = /^data:(?:text\/|application\/(?:json|xml))[^,]*;base64,/

/**
 * `value` with every text in it changed, attached text files included. Whatever didn't change is the same object as before.
 * Pictures and other binary data stay as they are.
 */
export function mapText(value, change) {
  if (typeof value === "string") {
    const start = attached.exec(value)?.[0]
    if (!start) return change(value)
    const inside = Buffer.from(value.slice(start.length), "base64").toString()
    const changed = change(inside)
    return changed === inside ? value : start + Buffer.from(changed).toString("base64")
  }
  if (Array.isArray(value)) {
    const items = value.map((item) => mapText(item, change))
    return items.every((item, index) => item === value[index]) ? value : items
  }
  if (value === null || typeof value !== "object" || ArrayBuffer.isView(value)) return value
  const before = Object.entries(value)
  const after = before.map(([key, item]) => [change(key), mapText(item, change)])
  if (after.every(([key, item], index) => key === before[index][0] && item === before[index][1])) return value
  return Object.assign(Object.create(Object.getPrototypeOf(value)), Object.fromEntries(after))
}

export function redact(value) {
  if (forms.size === 0) return value
  const list = known()
  return mapText(value, (text) => list.reduce((rest, form) => rest.replaceAll(form, hidden), text))
}

export const isHiding = () => forms.size > 0
