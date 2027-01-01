// Contract fixtures run through both server notification producers.
import quietReplyCases from "../../apple/Tests/StockOpenCode/quiet-replies.json" with { type: "json" };
export { quietReplyCases };

const wake = (metadata) => ({ type: "synthetic", metadata });
const worker = wake({ source: "subagent", state: "completed" });
export const protectedSuffixes = [
  ["failed worker", [wake({ source: "subagent", state: "error" })]],
  ["cancelled worker", [wake({ source: "subagent", state: "cancelled" })]],
  ...["unbound-updates", "unbound-result-return", "unbound-wrap-up", "unbound-earlier"].map((source) => [source, [worker, wake({ source })]]),
];
export const failureProse = "The backup failed: disk full.";
export const marker = "<quiet>No update.</quiet>";

// The first twelve rows are the base permutations; exercise additional native
// seams without keeping a second copy of the reply or its expected wording.
export const mixedQuietOrders = quietReplyCases.slice(0, 12)
  .flatMap(({ id, parts: [full], visibleText, alert }) => {
    const lines = full.split("\n");
    // Split inside both kinds of delimiters as well as between native text parts.
    const splitTags = full.split(/(?<=<qu|<\/qui)(?=iet>|et>)/u);
    return [
      ["one part", [full]],
      ["line parts", lines.map((line, i) => line + (i < lines.length - 1 ? "\n" : ""))],
      ["split tags", splitTags],
      ["split payloads", full.split(/(?<=<quiet>The back|<quiet>No up)(?=up|date)/u)],
      ["adjacent parts", lines],
    ].map(([layout, parts]) => ({
      order: id, layout, parts, folds: !alert && layout !== "adjacent parts",
      expected: (visibleText || lines[0]).replace(/\s+/gu, " "),
    }));
  });
