# dmgbuild settings for the DoubleTapDrag installer: the app on the left, an
# Applications shortcut on the right, an arrow and a one-line hint behind them.
# Used by build.sh:  dmgbuild -s dmg/settings.py -D app=... -D background=... -D icon=... NAME OUT.dmg
import os.path

app = defines["app"]
appname = os.path.basename(app)

format = "UDZO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = defines["icon"]
background = defines["background"]

window_rect = ((200, 120), (600, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
arrange_by = None
icon_size = 128
text_size = 13
label_pos = "bottom"
icon_locations = {
    appname: (160, 175),
    "Applications": (440, 175),
}
