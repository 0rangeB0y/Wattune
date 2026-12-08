"""Configure the public iOS OAuth client ID locally; never accepts a password or client secret."""
import argparse
from pathlib import Path
import re

def settings(client_id):
    if not re.fullmatch(r"[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com",client_id):
        raise ValueError("Use the iOS OAuth client ID ending in .apps.googleusercontent.com, not an API key.")
    reversed_id = '.'.join(reversed(client_id.split('.')))
    return f"WATTUNE_GOOGLE_CLIENT_ID = {client_id}\nWATTUNE_GOOGLE_REVERSED_CLIENT_ID = {reversed_id}\n"

if __name__ == '__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--client-id',required=True)
    args=parser.parse_args()
    target=Path(__file__).resolve().parent/'ios/GoogleDrive.local.xcconfig'
    target.write_text(settings(args.client_id),encoding='utf-8')
    print('Local Google configuration saved. Rebuild Wattune in Xcode. This configuration is excluded from Git.')
