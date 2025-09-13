#!/bin/bash

# This script automates the entire process: fork, deploy, execute

set -e  # Exit on error


# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
RPC_URL=${SEPOLIA_RPC_URL:-"https://lb.drpc.org/ogrpc?network=sepolia&dkey=AsCWb9aYukugqNphr9pEGw4L18lgcdMR8LZPEklbR4ac"}
CHAIN_ID=1
ANVIL_PORT=8545
VERBOSITY=""
PRIVATE_KEY=${PRIVATE_KEY:-$(grep PRIVATE_KEY .env | cut -d '=' -f2)}

# Function to print colored output
print_step() {
    echo -e "${BLUE}$1${NC}"
}

print_success() {
    echo -e "${GREEN}✅ $1${NC}"
}

print_warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

print_error() {
    echo -e "${RED}❌ $1${NC}"
}

# Function to check if a command exists
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Function to check if port is in use
port_in_use() {
    lsof -i :$1 >/dev/null 2>&1
}

# Function to kill anvil if running
kill_anvil() {
    if port_in_use $ANVIL_PORT; then
        print_warning "Killing existing Anvil process on port $ANVIL_PORT"
        pkill -f anvil || true
        sleep 2
    fi
}

# Function to start anvil
start_anvil() {
    print_step "Starting Anvil fork..."
    anvil -vvvvv --fork-url "$RPC_URL" --chain-id $CHAIN_ID --port $ANVIL_PORT --host 0.0.0.0 >trace.txt 2>&1 &
    
    ANVIL_PID=$!
    
    echo "Anvil PID: $ANVIL_PID"
    sleep 5  # Wait for anvil to start
    
    # Check if anvil is running
    if ! port_in_use $ANVIL_PORT; then
        print_error "Failed to start Anvil"
        exit 1
    fi
    
    print_success "Anvil started successfully on port $ANVIL_PORT"
}

# Function to run the flashloan demo
run_demo() {
    print_step "Running test script..."
    
    LOCAL_RPC="http://localhost:$ANVIL_PORT"
    
    if [ "$VERBOSITY" == "diamond" ]; then
    forge script script/DeployDiamond.s.sol:DeployDiamond \
    --rpc-url $RPC_URL \
        --private-key $PRIVATE_KEY \
        --slow \
        -vv >trace.txt 2>&1
    elif [ "$VERBOSITY" == "deploywithlib" ]; then
    forge script script/DeployWithLib.sol:DeployWithLib \
    --rpc-url $RPC_URL \
    --private-key $PRIVATE_KEY \
    --force \
    -vvvv >trace.txt 2>&1
    elif [ "$VERBOSITY" == "grant" ]; then
    forge script script/GrantRole.s.sol:DeployDiamond \
    --rpc-url $RPC_URL \
    --private-key $PRIVATE_KEY \
    --force \
    -vv >trace.txt 2>&1
    elif [ "$VERBOSITY" == "transfer" ]; then
    forge script script/TransferManage.s.sol:DeployDiamond \
    --rpc-url $RPC_URL \
    --private-key $PRIVATE_KEY \
    --force \
    --broadcast \
    --skip-simulation \
    -vv >trace.txt 2>&1
    elif [ "$VERBOSITY" == "update" ]; then
    forge script script/UpdateFacet.s.sol:UpgradeAllFacets \
    --rpc-url $RPC_URL \
    --private-key $PRIVATE_KEY \
    --force \
    -vvvv >trace.txt 2>&1
    elif [ "$VERBOSITY" == "upgradeactions" ]; then
    forge script script/UpgradeActionsFacet.s.sol:UpgradeActionsFacet \
    --rpc-url $RPC_URL \
    --private-key $PRIVATE_KEY \
    --force \
    -vvvv >trace.txt 2>&1
    else
    forge script script/LP2.s.sol:DeployScript \
    --rpc-url $RPC_URL \
    --force \
    --private-key $PRIVATE_KEY \
    -vv >trace.txt 2>&1
    fi
}

# Function to cleanup
cleanup() {
    print_step "Cleaning up..."
    if [ ! -z "$ANVIL_PID" ] && kill -0 $ANVIL_PID 2>/dev/null; then
        kill $ANVIL_PID
        print_success "Anvil process killed"
    fi
}

# Trap to ensure cleanup on exit
trap cleanup EXIT

# Main execution
main() {
    print_step "Checking prerequisites..."
    
    # Check if required commands exist
    if ! command_exists forge; then
        print_error "forge not found. Please install Foundry: https://getfoundry.sh/"
        exit 1
    fi
    
    if ! command_exists anvil; then
        print_error "anvil not found. Please install Foundry: https://getfoundry.sh/"
        exit 1
    fi
    
    print_success "Prerequisites check passed"
    
    # Kill any existing anvil
    kill_anvil
    
    # Start anvil
    start_anvil
    
    # Wait a bit more for everything to stabilize
    print_step "Waiting for network to stabilize..."
    sleep 3
    
    # Run the demo
    if run_demo; then
        print_success "Test completed successfully!"
    else
        print_error "Test failed"
        exit 1
    fi
}

# Help function
show_help() {
    cat << EOF
CRV Flashloan Demo Runner

Usage: $0 [OPTION]

Options:
    -h, --help       Show this help message
    -r, --rpc URL    Set custom RPC URL (default: \$TEST1_RPC_URL)
    -q, --quiet      Run with minimal output (no eth_getStorageAt calls)
    -s, --simulation Run CRV acquisition simulation (no flashloan, guaranteed success)
    -l, --liquidation Execute real Curve liquidation with flashloan
    -L, --looping Execute looping Curve liquidation strategy
    -c, --crvusd  Execute with Curve crvUSD FlashLender (fee-free!)
    -u, --ultimate Execute ULTIMATE 7-step strategy (most advanced!)
    -v, --verbose    Run with verbose output
    -vv, --debug     Run with debug output (shows all RPC calls)

Environment Variables:
    TEST1_RPC_URL    Your mainnet RPC endpoint

Examples:
    # Clean output (recommended)
    $0

    # Quiet mode (minimal output)
    $0 --quiet

    # Simulation mode (guaranteed CRV acquisition success)
    $0 --simulation

    # Liquidation mode (execute real Curve liquidation)
    # Looping liquidation mode (execute looping strategy)
    $0 --looping
    $0 --liquidation
    
    # crvUSD FlashLender mode (fee-free!)
    $0 --crvusd
    
    # Ultimate strategy mode (most advanced!)
    $0 --ultimate

    # Verbose mode (if you want to see details)
    $0 --verbose

    # Using custom RPC
    $0 -r "https://eth-mainnet.g.alchemy.com/v2/your_key"

EOF
}

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--help)
            show_help
            exit 0
            ;;
        -r|--rpc)
            RPC_URL="$2"
            shift 2
            ;;
        -q|--quiet)
            VERBOSITY="quiet"
            shift
            ;;
        -d|--diamond)
            VERBOSITY="diamond"
            shift
            ;;  
        -g|--grant)
            VERBOSITY="grant"
            shift
            ;;
        -t|--transfer)
            VERBOSITY="transfer"
            shift
            ;;
        -u|--update)
            VERBOSITY="update"
            shift
            ;;
        -ua|--upgradeactions)
            VERBOSITY="upgradeactions"
            shift
            ;;
        -dw|--deploywithlib)
            VERBOSITY="deploywithlib"
            shift
            ;;
        *)
            print_error "Unknown option: $1"
            show_help
            exit 1
            ;;
    esac
done

# Run main function
main 