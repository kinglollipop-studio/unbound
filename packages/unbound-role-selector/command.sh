# Bash reads this before a command that OpenCode starts. When the server runs out of memory, Linux then ends the largest
# command instead of OpenCode and every conversation with it.
unset BASH_ENV
{ echo 500 > /proc/self/oom_score_adj; } 2>/dev/null || :
