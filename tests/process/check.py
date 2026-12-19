import sys
from operation import run

run(sys.argv[1], {"base": "/base", "left": "/left", "right": "/right"}, """
test ! -e /base/token
test ! -e /base/branch
test "$(cat /left/result)" = left
test "$(cat /right/result)" = right
cmp /left/token /right/token
sha256sum -c /base/hash < /left/token
""")
