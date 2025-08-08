import requests
from web3 import Web3
import os
from dotenv import load_dotenv

load_dotenv()
w3 = Web3(Web3.HTTPProvider('https://arb1.arbitrum.io/rpc'))
private_key = os.getenv('PRIVATE_KEY')
account = w3.eth.account.from_key(private_key)
address = account.address

oracle_abi = [...]  # Your ABI from before

# Example: List of assets you track
assets = [
    {
        'token_address': '0x...',  # Asset contract address
        'oracle_address': '0x...', # Deployed oracle contract for this asset
    },
    # Add more...
]

def get_price_from_dexscreener(token_address):
    url = f'https://api.dexscreener.io/latest/dex/tokens/{token_address}'
    resp = requests.get(url)
    if resp.status_code == 200 and "pairs" in resp.json():
        return float(resp.json()["pairs"][0]["priceUsd"])
    return None

def update_oracle(oracle_addr, new_price):
    contract = w3.eth.contract(address=oracle_addr, abi=oracle_abi)
    nonce = w3.eth.get_transaction_count(address)
    tx = contract.functions.updatePrice(int(new_price * 1e18)).build_transaction({
        'chainId': 42161,
        'gas': 200_000,
        'gasPrice': w3.to_wei('1', 'gwei'),
        'nonce': nonce
    })
    signed = w3.eth.account.sign_transaction(tx, private_key)
    tx_hash = w3.eth.send_raw_transaction(signed.raw_transaction)
    print(f"Updated oracle {oracle_addr} with price {new_price} (tx: {tx_hash.hex()})")

if __name__ == "__main__":
    for asset in assets:
        price = get_price_from_dexscreener(asset['token_address'])
        if price:
            update_oracle(asset['oracle_address'], price)
        else:
            print(f"Failed to get price for {asset['token_address']}")
