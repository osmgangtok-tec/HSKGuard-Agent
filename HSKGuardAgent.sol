// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

contract HSKGuardAgent {
    IERC20 public immutable usdc;
    address public owner;

    struct AgentConfig {
        uint256 maxPositionSize;   // Max USDC per trade (6 decimals)
        uint256 stopLossBps;       // Stop-loss in basis points (e.g., 300 = 3.00%)
        uint8 riskAppetite;        // 1 = Conservative, 2 = Balanced, 3 = Aggressive
        uint256 tradeFrequencySec; // Minimum cooldown between autonomous trades
        string targetAsset;        // e.g., "HSK/USDC" or "ETH/USDC"
        bool active;
    }

    struct Position {
        string pair;
        uint256 entryPrice;        // Scaled by 1e6 (e.g., 1_250000 = $1.25)
        uint256 sizeUsdc;          // Position size in USDC (6 decimals)
        int256 realizedPnl;        // Cumulative realized PnL in USDC (6 decimals)
        uint256 lastTradeTime;
        bool isOpen;
    }

    mapping(address => uint256) public vaultBalance;
    mapping(address => AgentConfig) public configs;
    mapping(address => Position) public positions;

    event Deposited(address indexed user, uint256 amount);
    event ConfigUpdated(address indexed user, uint256 maxPos, uint256 stopLossBps, uint8 riskAppetite, string targetAsset);
    event AutonomousTradeExecuted(address indexed user, string action, string pair, uint256 sizeUsdc, uint256 executionPrice);
    event StopLossTriggered(address indexed user, string pair, uint256 exitPrice, int256 pnl);

    constructor(address _usdcAddress) {
        usdc = IERC20(_usdcAddress);
        owner = msg.sender;
    }

    function depositUsdc(uint256 amount) external {
        require(amount > 0, "Amount must be > 0");
        require(usdc.transferFrom(msg.sender, address(this), amount), "USDC transfer failed");
        vaultBalance[msg.sender] += amount;
        emit Deposited(msg.sender, amount);
    }

    function updateAgentRules(
        uint256 _maxPositionSize,
        uint256 _stopLossBps,
        uint8 _riskAppetite,
        uint256 _tradeFrequencySec,
        string calldata _targetAsset,
        bool _active
    ) external {
        require(_stopLossBps > 0 && _stopLossBps <= 5000, "Stop loss 0.01% - 50%");
        require(_riskAppetite >= 1 && _riskAppetite <= 3, "Risk tier 1-3");

        configs[msg.sender] = AgentConfig({
            maxPositionSize: _maxPositionSize,
            stopLossBps: _stopLossBps,
            riskAppetite: _riskAppetite,
            tradeFrequencySec: _tradeFrequencySec,
            targetAsset: _targetAsset,
            active: _active
        });

        emit ConfigUpdated(msg.sender, _maxPositionSize, _stopLossBps, _riskAppetite, _targetAsset);
    }

    function executeAutonomousEntry(uint256 sizeUsdc, uint256 currentPrice) external {
        AgentConfig memory cfg = configs[msg.sender];
        require(cfg.active, "Agent is paused");
        require(sizeUsdc <= cfg.maxPositionSize, "Exceeds max position size");
        require(vaultBalance[msg.sender] >= sizeUsdc, "Insufficient vault USDC");
        require(!positions[msg.sender].isOpen, "Position already open");

        positions[msg.sender] = Position({
            pair: cfg.targetAsset,
            entryPrice: currentPrice,
            sizeUsdc: sizeUsdc,
            realizedPnl: positions[msg.sender].realizedPnl,
            lastTradeTime: block.timestamp,
            isOpen: true
        });

        emit AutonomousTradeExecuted(msg.sender, "OPEN_LONG", cfg.targetAsset, sizeUsdc, currentPrice);
    }

    function evaluateMarketAndSettle(uint256 livePrice) external {
        Position storage pos = positions[msg.sender];
        AgentConfig memory cfg = configs[msg.sender];
        require(pos.isOpen, "No open position");

        int256 priceDelta = int256(livePrice) - int256(pos.entryPrice);
        int256 pnl = (priceDelta * int256(pos.sizeUsdc)) / int256(pos.entryPrice);

        uint256 stopPrice = pos.entryPrice - ((pos.entryPrice * cfg.stopLossBps) / 10000);
        bool hitStopLoss = livePrice <= stopPrice;

        pos.realizedPnl += pnl;
        pos.isOpen = false;
        pos.lastTradeTime = block.timestamp;

        if (pnl >= 0) {
            vaultBalance[msg.sender] += uint256(pnl);
        } else {
            uint256 loss = uint256(-pnl);
            vaultBalance[msg.sender] = vaultBalance[msg.sender] > loss ? vaultBalance[msg.sender] - loss : 0;
        }

        if (hitStopLoss) {
            emit StopLossTriggered(msg.sender, pos.pair, livePrice, pnl);
        } else {
            emit AutonomousTradeExecuted(msg.sender, "CLOSE_PROFIT", pos.pair, pos.sizeUsdc, livePrice);
        }
    }

    function withdrawUsdc(uint256 amount) external {
        require(vaultBalance[msg.sender] >= amount, "Insufficient balance");
        vaultBalance[msg.sender] -= amount;
        require(usdc.transfer(msg.sender, amount), "Transfer failed");
    }
}

