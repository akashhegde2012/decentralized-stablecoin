// SPDX-License-Identifier: SEE LICENSE IN LICENSE
pragma solidity ^0.8.18;
import {DecentralizedStableCoin} from "./DecentralizedStableCoin.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";

/**
* @title DSCEngine
* @author Akash
* This system is designed to be minimal and have tokens maintian 1Token == 1$ Peg
* This stable coin properties are
* 1. Exogenous Collateral
* 2. Algorithmically stable
* 3. Dollar pegged
*
* It is similar to DAI if it had no governance, no fees and was only backed by WETH aand WBTC
*
* Our dsc system should always be overcollateralized, at no point should the value of all collateral <= the value of all the DSC.
*
* @notice This contract is the core of DSC system, It handles all the logic for mining and redeeming DSC aswell as deposit andwithdrawing collateral
* @notice This is very loosely based on the makerDAO DSS (DAI) system.
*/
contract DSCEngine is ReentrancyGuard {

    //////////////////
    //Errors        //
    //////////////////

    error DSCEngine__NeedsMoreThanZero();
    error DSCEngine__TokenNotAllowed();
    error DSCEngine__TransferFailed();
    error DSCEngine__TokenAddressAdndPriceFeedAddressMustBeSameLength();
    error DSCEngine__BreaksHealthFactor(uint256 healthFactor);
    error DSCEngine__HealthFactorOk();
    error DSCEngine__MintFailed();
    error DSCEngine__HealthFactorNotImproved();
    
    //////////////////
    //State Vars    //
    //////////////////

    mapping(address token => address priceFeed) private s_priceFeeds;
    DecentralizedStableCoin private immutable i_dsc;
    mapping(address user => mapping(address token => uint256 amount)) private s_collateralDeposited;
    mapping(address user => uint256 dscMinted) private s_DSCMinted;
    address[] private s_collateralTokens;

    uint256 private constant ADDITIONAL_FEED_PRECISION = 1e10;
    uint256 private constant PRECISION = 1e18;
    uint256 private constant LIQUIDATION_THRESHOLD = 50; // 200% over collateralized
    uint256 private constant MIN_HEALTH_FACTOR = 1;
    uint256 private constant LIQUIDATION_BONUS = 5; // 200% over collateralized
    //////////////////
    // ext functions//
    //////////////////

    event CollateralDeposited(address indexed user, address indexed token, uint256 indexed amount);
    event CollateralRedeemed(address indexed redeemedFrom, address indexed redeemedTo, address indexed token, uint256 amount);

    //////////////////
    //modifiers     //
    //////////////////

    modifier moreThanZero(uint256 _amount) {
        if (_amount == 0) {
            revert DSCEngine__NeedsMoreThanZero();
        }
        _;
    }
    modifier isAllowedToken(address _token) {
        if(s_priceFeeds[_token] == address(0)) {
            revert DSCEngine__TokenNotAllowed();
        }
        _;
    }
    
    //////////////////
    //functions     //
    //////////////////
    constructor(address[] memory _tokenAddresses, address[] memory _priceFeedAddresses, address dscAddress) {
        // usd price feeds
        if (_tokenAddresses.length != _priceFeedAddresses.length) {
            revert DSCEngine__TokenAddressAdndPriceFeedAddressMustBeSameLength();
        }
        //ETh/usd, BTC/USD
        for (uint256 i = 0; i< _tokenAddresses.length; i++) {
            s_priceFeeds[_tokenAddresses[i]] = _priceFeedAddresses[i];
            s_collateralTokens.push(_tokenAddresses[i]);
        }
        i_dsc = DecentralizedStableCoin(dscAddress);
    }
    
    //////////////////
    // ext functions//
    //////////////////

    /**
     *
     * @param _tokenCollateralAddress address of the token to deposit as collateral
     * @param _amountCollateral Collateral amount to deposit
     * @param _amountDscToMint Amount of DSC to mint
     * @notice this function will deposit your collateral and mint the DSC in one transaction only
    */
    function depositCollateralAndMintDsc(address _tokenCollateralAddress, uint256 _amountCollateral, uint256 _amountDscToMint) external {
        depositCollateral(_tokenCollateralAddress, _amountCollateral);
        mintDsc(_amountDscToMint);
    }

    function depositCollateral(address _tokenCollateralAddress, uint256 _amountCollateral)
    public moreThanZero(_amountCollateral) isAllowedToken(_tokenCollateralAddress) nonReentrant {
        /**
        * @notice this follows CEI, checks, effects, interactions
        * @param _tokenCollateralAddress the address of token to deposit as collateral
        * @param _amountCollateral the amount of collateral to deposit
        */
        s_collateralDeposited[msg.sender][_tokenCollateralAddress] += _amountCollateral;
        emit CollateralDeposited(msg.sender, _tokenCollateralAddress, _amountCollateral);
        bool success = IERC20(_tokenCollateralAddress).transferFrom(msg.sender, address(this), _amountCollateral);
        if (!success) {
            revert DSCEngine__TransferFailed();
        }
    }

    // to redeem 
    // 1. health factor must be > 1 after pulled
    // Check effects interactions
    function redeemCollateral(address _tokenCollateralAddress, uint256 _amountCollateral) 
    public nonReentrant moreThanZero(_amountCollateral) {
        // 100 - 1000 will revert
        _redeemCollateral(_tokenCollateralAddress, _amountCollateral, msg.sender, msg.sender);
        _revertIfHealthFactorIsBroken(msg.sender);
    }


    /**
     * 
     * @param _tokenCollateralAddress address of the token to redeem as collateral
     * @param _amountCollateral amount collateral to redeem
     * @param _amountDscToBurn amount of DSC to burn
     * @notice this burns DSC and redeems collateral
     */
    function redeemCollateralForDsc(address _tokenCollateralAddress, uint256 _amountCollateral, uint256 _amountDscToBurn) external {
        redeemCollateral(_tokenCollateralAddress, _amountCollateral);
        burnDsc(_amountDscToBurn);
        // redeem collateral checks health factlr
    }

    function burnDsc(uint256 _amountDscToBurn) public moreThanZero(_amountDscToBurn) nonReentrant {

        _burnDsc(msg.sender, _amountDscToBurn, msg.sender);
        _revertIfHealthFactorIsBroken(msg.sender); // this might not be needed
    }

    // if collateral value is greater than DSC amount
    // Price feeds, values ...
    function mintDsc(uint256 _amountDscToMint) public moreThanZero(_amountDscToMint) nonReentrant 
    /**
    * @notice follows CEI
    * @param _amouuntDscToMint is the amount of Decentralized stable coin to mint
    * @notice they must have more collateral value than the minimum threshold
    */
    {
        s_DSCMinted[msg.sender] += _amountDscToMint;
        // if minted too much - $150 dsc with $100 worth of eth revert it

        _revertIfHealthFactorIsBroken(msg.sender);
        bool minted = i_dsc.mint(msg.sender, _amountDscToMint);
        if (!minted) {
            revert DSCEngine__MintFailed();
        }
    }

    // if someones collateral value goes down then they can be liquidated by anyone who calls this
    

    /**
    * @param _collateral the collateral to liquidate
    * @param _user the user to liquidate
    * @param _debtToCover the amount of DSC to burn
    * @notice can partially liquidate a user and get liquidation bonus
    * @notice this function working assumes we will have 200% over collateralized
    * @notice a known bug would be if the protocol were 100% or less collateralized and couldnt incentivise the liquidators 
    * @notice if a collateral plummets before being liquidated
     */
    function liquidate(address _collateral, address _user, uint256 _debtToCover) external
    moreThanZero(_debtToCover) nonReentrant {
        // value of collateral drops then liquidate the collateral
        uint256 startingHealthFactor = _healthFactor(_user);
        if (startingHealthFactor >= MIN_HEALTH_FACTOR) {
            revert DSCEngine__HealthFactorOk();
        }
        // burn their DSC, reduce their debt, and get their collateral
        uint256 tokenAmountFromDebtCovered = getTokenAmountFromUsd(_collateral, _debtToCover);
        // give them 10% bohus
        // give &10 bohus for 100 dSc
        // we should implement a feature to liquicate in the event protocol is insolvent4

        // 0.5 ETH * .1 = 0.005 ETH
        uint256 bonusCollateral = (tokenAmountFromDebtCovered * LIQUIDATION_BONUS) / 100;
        uint256 totalCollateralToRedeem = tokenAmountFromDebtCovered + bonusCollateral;
        _redeemCollateral(_collateral, totalCollateralToRedeem, _user, msg.sender);
        _burnDsc(_user, _debtToCover, msg.sender);

        uint256 endingUserHealthFactor = _healthFactor(_user);
        if (endingUserHealthFactor <= startingHealthFactor) {
            revert DSCEngine__HealthFactorNotImproved();
        }
        _revertIfHealthFactorIsBroken(msg.sender);
    }

    // threshhold to 150%

    // Hey if someone pays back your minted DSC they can have all your collateral for a discount
    function getHealthFactor() external view {

    }
    
    //////////////////
    // int functions//
    //////////////////

    function _redeemCollateral(address _tokenCollateralAddress, uint256 _amountCollateral, address _from, address _to) internal {
         s_collateralDeposited[_from][_tokenCollateralAddress] -= _amountCollateral;
        emit CollateralRedeemed(_from, _to, _tokenCollateralAddress, _amountCollateral);
        // calculate health factor after
        bool success = IERC20(_tokenCollateralAddress).transfer(_to, _amountCollateral);
        if (!success) {
            revert DSCEngine__TransferFailed();
        }
    }

    /*
    * Low-level internal function, don't call unless the parent checks health factor
    */
    function _burnDsc(address _onBehalfOf, uint256 _amountDscToBurn, address _dscFrom) internal {
        s_DSCMinted[_onBehalfOf] -= _amountDscToBurn;
        bool success = i_dsc.transferFrom(_dscFrom, address(this), _amountDscToBurn);
        if (!success) {
            revert DSCEngine__TransferFailed();
        }
        i_dsc.burn(_amountDscToBurn);
    }

    /*
    * Returns how close the user is to liquidation
    * if goes below 1, can be liquidated
    * */
    function _getAccountInformation(address _user) private view returns(uint256 totalDscMinted, uint256 collateralValueInUsd) {
        totalDscMinted = s_DSCMinted[_user];
        collateralValueInUsd = getAccountCollateralValue(_user);
        return (totalDscMinted, collateralValueInUsd);
    }
    function _healthFactor(address _user) private view returns(uint256) {
        // total DSC minted
        // total collateral value
        // value > total dsc minted

        (uint256 totalDscMinted, uint256 totalCollateralValueInUsd) = _getAccountInformation(_user);
        if (totalDscMinted == 0) {
            return type(uint256).max;
        }
        uint256 collateralAdjustedForThreshold = (totalCollateralValueInUsd * LIQUIDATION_THRESHOLD)/100;
        // $1000 eth * 50 = 50000 / 100 = 500;
        // 150 * 50 = 7500 / 100 = 75 / 100 < 1
        return (collateralAdjustedForThreshold * PRECISION) /totalDscMinted; // 150 %
    }
    // check hf - enough collateral?
    // revert if bad
    function _revertIfHealthFactorIsBroken(address _user) internal view {
        uint256 userHealthFactor = _healthFactor(_user);
        if(userHealthFactor < MIN_HEALTH_FACTOR) {
            revert DSCEngine__BreaksHealthFactor(userHealthFactor);
        }
    }
        
    //////////////////
    // pub view functions//
    //////////////////
    function getAccountCollateralValue(address _user) public view returns(uint256) {
        // loop through each collateral token, get the amount,
        // map to price to get the usd value
        uint256 totalCollateralValueInUsd = 0;
        for(uint256 i = 0; i< s_collateralTokens.length; i++) {
            address token = s_collateralTokens[i];
            uint256 amount = s_collateralDeposited[_user][token];
            totalCollateralValueInUsd += getUsdValue(token, amount);
        }
        return totalCollateralValueInUsd;
    }

    function getUsdValue(address _token, uint256 _amount) public view returns(uint256) {
        // get pricefeed for token * amount
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_priceFeeds[_token]);
        (, int256 price,,,) = priceFeed.latestRoundData();
        // 1 eth = $1000
        // the returned value from chainlink will be 1000 * 1e8;
        // 1e8 = 10^8
        return (uint256(price) * ADDITIONAL_FEED_PRECISION * _amount) / PRECISION;
    }

    function getTokenAmountFromUsd(address _token, uint256 _usdAmount) public view returns(uint256) {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_priceFeeds[_token]);
        (, int256 price , , ,) = priceFeed.latestRoundData();
        return (_usdAmount * PRECISION) /(uint256(price) * ADDITIONAL_FEED_PRECISION);
    }

    function getAccountInformation(address _user) external view returns(uint256 totalDscMinted, uint256 collateralValueInUsd) {
        (totalDscMinted, collateralValueInUsd) = _getAccountInformation(_user);
    }
}