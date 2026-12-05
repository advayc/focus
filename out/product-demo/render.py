"""Render the Focus take with native captures, a drawn cursor, and the supplied song."""
from pathlib import Path
import json
import math
import subprocess

from PIL import Image, ImageDraw, ImageFilter, ImageFont, ImageOps

HERE = Path(__file__).resolve().parent
TAKE = HERE / "take"
MUSIC = HERE.parents[1] / "media" / "Lavender Buds.m4a"
WIDTH, HEIGHT = 1920, 1080
PLAYBACK_SCALE = 1.22
FPS = 60
RESAMPLE = Image.Resampling.LANCZOS

def font(size, bold=False):
    return ImageFont.truetype("/System/Library/Fonts/HelveticaNeue.ttc", size, index=1 if bold else 0)

def source(name, crop=None):
    im = Image.open(TAKE / name).convert("RGB")
    if crop:
        im = im.crop(tuple(round(factor * length) for factor, length in zip(crop, im.size * 2)))
    return im

def window(im, max_size, title="Focus", address=None, chrome=None):
    im = ImageOps.contain(im, tuple(round(n * 1.18) for n in max_size), RESAMPLE)
    width, height = im.size
    bar = 52 if address else 35
    tile = Image.new("RGBA", (width, height + bar), "#29292b")
    if chrome:
        # Keep the real window controls at their captured scale and extend the blank title bar.
        native = source(chrome).crop((0, 0, 640, 64))
        native = native.resize((350, bar), RESAMPLE)
        tile.paste(Image.new("RGBA", (width, bar), native.getpixel((345, bar//2))), (0, 0))
        tile.paste(native, (0, 0))
    tile.paste(im, (0, bar))
    draw = ImageDraw.Draw(tile)
    draw.line((0, bar - 1, width, bar - 1), fill="#464649")
    if not chrome:
        for x, color in zip((19, 37, 55), ("#ff615a", "#ffbd2e", "#2acb42")):
            draw.ellipse((x-5, bar // 2 - 5, x+5, bar // 2 + 5), fill=color)
        if address:
            draw.rounded_rectangle((94, 9, width - 21, bar - 9), radius=12, fill="#3a3a3c")
            draw.text((113, bar // 2), address, font=font(17), fill="#ebebeb", anchor="lm")
        else:
            draw.text((width//2, bar//2), title, font=font(15, True), fill="#eeeeef", anchor="mm")
    mask = Image.new("L", tile.size)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, width-1, height+bar-1), radius=21, fill=255)
    tile.putalpha(mask)
    shadow = Image.new("RGBA", (width+86, height+bar+90))
    alpha = Image.new("L", shadow.size)
    alpha.paste(mask.point(lambda p: p * 0.61), (43, 53))
    shadow.putalpha(alpha.filter(ImageFilter.GaussianBlur(20)))
    shadow.alpha_composite(tile, (43, 30))
    return shadow

bg = ImageOps.fit(source("wallpaper.png"), (WIDTH, HEIGHT), centering=(0.50, 0.45), method=RESAMPLE)
scrim = Image.new("RGB", bg.size, "#10182e")
bg = Image.blend(bg, scrim, 0.25)
fade = Image.new("L", bg.size)
fade.putdata([round(180 * max(0, 1-x/960)**1.35) for _ in range(HEIGHT) for x in range(WIDTH)])
bg.paste(scrim, (0, 0), fade)

song_file = "song.jpg" if (TAKE / "song.jpg").exists() else "timer.jpg"
timer = window(source(song_file, (.18, .104, .815, .778)), (932, 585), chrome="native-weekly.png")
pomo = window(source("pomodoro.jpg", (.32, .26, .68, .88)), (900, 622), chrome="native-weekly.png")
music = window(source(song_file, (.207, .544, .78, .785)), (865, 622), chrome="native-weekly.png")
settings = window(source("native-settings.png", (.285, .111, .715, .928)), (900, 620), chrome="native-settings.png")
blocklist = window(source("blocklist.jpg", (.365, .235, .635, .865)), (900, 620), chrome="native-weekly.png")
website = window(source("site.png", (.19, .09, .82, .87)), (916, 602), address="reddit.com")
open_app = window(source("app-before.png", (0, .07, 1, 1)), (924, 613), title="Reading List")
blocked_app = window(source("app-cover.png", (0, .07, 1, 1)), (924, 613), title="Reading List")
history = window(source("native-weekly.png", (.004, .117, .996, .68)), (950, 643), chrome="native-weekly.png")

# Length, title, subtitle, native capture, cursor target, replacement after click.
scenes = [
    (3.2, "Focus for Mac", "Make time for what you’re working on.", timer, None, None),
    (4.1, "Work in rounds", "Pomodoro focus, short breaks, and long breaks.", pomo, (.38, .13), None),
    (4.1, "Spotify controls", "Playback controls work alongside the timer.", music, (.435, .50), None),
    (4.1, "Make it yours", "Change timer colors, layout, and music settings.", settings, (.28, .24), None),
    (3.25, "Build your blocklist", "Choose which websites and apps to block.", blocklist, (.35, .28), None),
    (3.35, "Block websites", "A browser view of a refused connection.", website, None, None),
    (4.8, "Block apps", "Focus covers the window and intercepts shortcuts.", open_app, (.43, .44), blocked_app),
    (4.5, "See your week", "Browse seven days of sessions and open the details sidebar.", history, None, None),
]

def ease(p):
    p = min(max(p, 0), 1)
    return p*p*(3-2*p)

cursor_geometry = json.loads((TAKE / "cursor-geometry.json").read_text())
cursors = {}
for name, geometry in cursor_geometry.items():
    scale = 1.10
    sprite = Image.open(TAKE / f"cursor-{name}.png").convert("RGBA")
    sprite = sprite.resize((round(geometry["width"]*scale), round(geometry["height"]*scale)), RESAMPLE)
    cursors[name] = (sprite, geometry["x"]*scale, geometry["y"]*scale)

def pointer(frame, x, y, hand, click):
    if click is not None:
        radius = 11 + 24*click
        shade = Image.new("RGBA", (81, 81), (0, 0, 0, 0))
        ImageDraw.Draw(shade).ellipse((40-radius, 40-radius, 40+radius, 40+radius),
                                     outline=(255, 232, 193, round(136*(1-click))), width=2)
        frame.paste(shade, (round(x)-40, round(y)-40), shade)
    sprite, hot_x, hot_y = cursors["hand" if hand else "arrow"]
    frame.paste(sprite, (round(x-hot_x), round(y-hot_y)), sprite)

def wrap(text, face, max_width):
    lines = []
    line = ""
    for word in text.split():
        candidate = f"{line} {word}".strip()
        if line and face.getlength(candidate) > max_width:
            lines.append(line)
            line = word
        else:
            line = candidate
    return "\n".join([*lines, line])

def base(title, subtitle):
    frame = bg.copy()
    draw = ImageDraw.Draw(frame)
    title_face = font(91, True)
    title_lines = wrap(title, title_face, 540)
    line_count = title_lines.count("\n") + 1
    title_top = 425 - (line_count - 1) * 52
    draw.multiline_text((112, title_top + 3), title_lines, font=title_face, fill="#111a2d", spacing=0)
    draw.multiline_text((112, title_top), title_lines, font=title_face, fill="#fff8e9", spacing=0)
    body_face = font(33)
    title_bottom = draw.multiline_textbbox((112, title_top), title_lines, font=title_face, spacing=0)[3]
    draw.multiline_text((118, max(555, title_bottom + 32)), wrap(subtitle, body_face, 485),
                        font=body_face, fill="#fff4e8", spacing=9)
    return frame

def paint(scene, t, motion=True):
    length, title, subtitle, tile, goal, change = scene
    frame = base_frames[title].copy()
    click_at = 1.7
    if change is not None and t >= click_at:
        tile = change
    enter = ease(t/.42) if motion else 1
    dx = round(29*(1-enter))
    dy = round(23*(1-enter))
    x = 1255 - tile.width//2 + dx
    y = (HEIGHT-tile.height)//2 + dy
    frame.paste(tile, (x,y), tile)
    if goal and motion:
        tx = x+43+goal[0]*(tile.width-86)
        ty = y+48+goal[1]*(tile.height-90)
        travel = ease((t-.48)/.78)
        leave = ease((t-length+.78)/.64)
        cx = tx + (1-travel)*138 + 90*leave
        cy = ty + (1-travel)*101 + 49*leave - 24*math.sin(math.pi*travel)
        clicked = (t-click_at)/.32 if change is not None and click_at <= t < click_at+.32 else None
        pointer(frame, cx, cy, change is not None and t >= click_at and leave < .01, clicked)
    draw = ImageDraw.Draw(frame)
    if title == "Block websites":
        draw.text((1255, 980), "Illustrative browser capture", font=font(22), fill="#fff4e8", anchor="mm")
    if title == "See your week":
        draw.text((1255, 980), "github.com/advayc/focus  ·  Music: Lavender Buds by MF DOOM",
                  font=font(22, True), fill="#fff4e8", anchor="mm")
    return frame

base_frames = {scene[1]: base(*scene[1:3]) for scene in scenes}
paint(scenes[0], 0, False).save(HERE / "focus-demo-poster.png")
for i, scene in enumerate(scenes):
    paint(scene, 2.3, False).resize((480, 270), RESAMPLE).save(TAKE / f"check-{i}.jpg", quality=92)

counts = [round(scene[0] * PLAYBACK_SCALE * FPS) for scene in scenes]
duration = sum(counts)/FPS
rendered = HERE / ".landscape-render.mp4"
cmd = [
    "ffmpeg", "-y", "-loglevel", "error", "-f", "rawvideo", "-pixel_format", "rgb24",
    "-video_size", f"{WIDTH}x{HEIGHT}", "-framerate", str(FPS), "-i", "pipe:0",
    "-ss", "7", "-i", str(MUSIC), "-map", "0:v:0", "-map", "1:a:0",
    "-af", f"volume=-5dB,afade=t=in:st=0:d=0.35,afade=t=out:st={duration-1.35}:d=1.35",
    "-t", str(duration), "-c:v", "libx264", "-preset", "fast", "-crf", "17", "-pix_fmt", "yuv420p",
    "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", str(rendered),
]
with subprocess.Popen(cmd, stdin=subprocess.PIPE) as encoder:
    previous = None
    for scene, count in zip(scenes, counts):
        for i in range(count):
            frame = paint(scene, i/(FPS*PLAYBACK_SCALE))
            if previous is not None and i < 20:
                frame = Image.blend(previous, frame, ease(i/19))
            encoder.stdin.write(frame.tobytes())
        previous = frame
    encoder.stdin.close()
    if encoder.wait() != 0:
        raise SystemExit("Video encode failed.")

rendered.replace(HERE / "focus-demo.mp4")
