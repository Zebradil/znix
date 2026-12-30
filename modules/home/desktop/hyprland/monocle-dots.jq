# Input: null. Args: $prev (window order per workspace from the last run), $ws
# (hyprctl activeworkspace), $clients (hyprctl clients).
# Outputs two lines: the new order, then the ashell custom module payload.

# A tab group is one entry in the layout, identified by its first window.
def entry: .grouped[0] // .address;

# Monocle cycles windows in the order they arrived on the workspace, which
# hyprctl does not expose: keep known windows in place and append new ones.
([$clients[] | select(.mapped and (.floating | not))]
  | group_by(.workspace.id)
  | map(
      (.[0].workspace.id | tostring) as $id
      | (reduce .[] as $c ([]; if index($c | entry) then . else . + [$c | entry] end)) as $now
      | (($prev[$id] // []) | map(select(. as $w | $now | index($w)))) as $kept
      | {key: $id, value: ($kept + ($now - $kept))}
    )
  | from_entries) as $order
| ($order[$ws.id | tostring] // []) as $windows
| [$clients[] | select(.visible and (.floating | not)) | entry] as $shown
| $order,
  {
    alt: "",
    # An empty text hides the module.
    text: (
      if $ws.tiledLayout == "monocle" and ($windows | length) > 1 then
        $windows | map(if . as $w | $shown | index($w) then "●" else "•" end) | join(" ")
      else "" end
    )
  }
