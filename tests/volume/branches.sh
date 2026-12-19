test "$(cat /left/value)" = original
echo changed > /left/value
rm /left/marker
test "$(cat /left/value)" = changed
test "$(cat /right/value)" = original
test -f /right/marker
