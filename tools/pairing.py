"""Read a controller's setup credentials locally over USB, without saving them."""
import argparse
import re
from pathlib import Path
import subprocess
from range_test import Board

# What a controller may call itself: kName in its config.h, e.g. pump-s3.
NAME = '[A-Za-z0-9][A-Za-z0-9 ._-]{0,25}'

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', required=True)
    parser.add_argument('--setup-card', action='store_true', help='Display a private QR code for the Water Pump app on this Mac')
    parser.add_argument('--mac-dialog', action='store_true', help='Show only the Bluetooth PIN in a Mac dialog')
    args = parser.parse_args()
    board = Board(args.port)
    try:
        for _ in range(5):
            board.send('pairing')
            info = board.wait_for('pairing', 1)
            if info:
                break
        else:
            raise SystemExit('No pairing reply. Check that the board is running pump/7 or later.')
        if 'phones' in info:
            print(f"{info['name']}   enrolled devices {info['phones']}/{info.get('capacity', 8)}")
            next_window = f"   next window {info['next']} s" if info.get('next') else ''
            print(f"Pairing {info.get('state', '?')}   {'open' if info['enrolling'] else 'closed'}"
                  f"{next_window}   BLE {info['power']} dBm   Wi-Fi {'on' if info['ap'] else 'off'}")
            if args.setup_card or args.mac_dialog:
                print('Use Water Pump beside the controller. Pump/6 uses no QR code or PIN.')
            return
        if args.setup_card:
            board.send('status')
            status = board.wait_for('status', 3)
            if not status or not re.fullmatch('[0-9a-f]{12}', status['id']) or not re.fullmatch(NAME, info['name']):
                raise SystemExit('Cannot confirm the controller identity.')
            if not info['ap'] or not re.fullmatch('[A-HJ-NP-Z2-9]{16}', info['password']):
                raise SystemExit('Controller Wi-Fi unavailable.')
    finally:
        board.close()
    name = info['name']
    code = int(info['pin'])
    if not code and args.mac_dialog:
        print(f"{name} uses PIN-free Bluetooth pairing.")
        return
    pin_label = f"{code:06d}" if code else "not required"
    if args.setup_card:
        subprocess.run(['swift', str(Path(__file__).with_name('setup_card.swift'))],
                       input=f"WP1:{status['id']}:{info['password']}\n", text=True, check=True)
    elif args.mac_dialog:
        if not re.fullmatch(NAME, name):
            raise SystemExit('Unexpected device name')
        subprocess.run(['osascript', '-'], input=(
            f'display dialog "Enter {code:06d} when Bluetooth asks to pair with {name}." '
            'with title "Water Pump" buttons {"Done"} default button "Done" giving up after 180'
        ), text=True, stdout=subprocess.DEVNULL)
    else:
        print(f"Controller  {name}\nBLE PIN     {pin_label}\nWi-Fi key   {info['password']}\nOpen        http://{info['ip']}/")
if __name__ == '__main__':
    main()
