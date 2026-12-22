const { expect } = require('chai');
const { ethers } = require('hardhat');
const { loadFixture, time } = require('@nomicfoundation/hardhat-network-helpers');
const { deploy, deployUpgradeable } = require('@amxx/hre/scripts');
const { Enum } = require('./helpers');
const { fixture } = require('./fixtures');

const STATUS = Enum('NULL', 'CREATED', 'SETTLED', 'CLAIMED');
const V1_STATUS = Enum('NULL', 'PENDING', 'EXECUTED', 'CANCELED');

const NAV_UNIT = 10n ** 18n;
const DAY = 86400;
const formatToken = (value) => ethers.parseUnits(value, 5);
const formatPrice = (value) => ethers.parseUnits(value, 6);
const tokenToStable = (amount, price) => (amount * price * 10n ** 18n) / 10n ** 11n; // 11 = 5 (token) + 6 (oracle)
const randomSalt = () => ethers.hexlify(ethers.randomBytes(32));
const coder = ethers.AbiCoder.defaultAbiCoder();
const transferAndCall = (token, signer) => token.connect(signer).getFunction('transferAndCall(address,uint256,bytes)');

async function receiptFixture() {
  const base = await fixture();
  const { accounts, contracts, IDS } = base;

  const rr = await deployUpgradeable('RedemptionReceipt', 'uups', [], {
    constructorArgs: [contracts.manager.target, contracts.redemption.target],
    initializer: false,
  });
  const receipt = await deployUpgradeable('Token', 'uups', ['Receipt EUTB/EURCV', 'rEUTB', 18], {
    constructorArgs: [contracts.manager.target, contracts.forwarder.target],
  });
  const stable = await deploy('ERC20DecimalsMock', [18]);

  const selector = (contract, fn) => contract.interface.getFunction(fn).selector;
  const RECEIPT_MINTER = IDS.burner; // reuse the burner group
  await contracts.manager.addGroup(rr, RECEIPT_MINTER);
  await contracts.manager.addGroup(rr, IDS.whitelisted);
  await contracts.manager.setRequirements(
    receipt,
    [selector(receipt, 'mint'), selector(receipt, 'burn')],
    [RECEIPT_MINTER]
  );
  await contracts.manager.setRequirements(receipt, [selector(receipt, 'transfer')], [IDS.whitelisted]);
  await contracts.manager.setRequirements(rr, [selector(rr, 'settleReceipt')], [IDS['operator-daily']]);

  await contracts.redemption.registerOutput(contracts.token, stable, true);
  await contracts.oracle.connect(accounts.operator).publishPrice(1, formatPrice('1'));
  await rr.setReceiptConfig(contracts.token, stable, receipt, contracts.oracle, 0);
  await contracts.token.mint(accounts.alice, formatToken('10000'));

  return { ...base, rr, receipt, stable };
}

describe('RedemptionReceipt', function () {
  const amount = formatToken('1000.12345');
  const navRequest = formatPrice('1.0321');
  const navD = formatPrice('1.0324');
  const minted = tokenToStable(amount, navRequest); // receiptNav = 1
  const proceeds = tokenToStable(amount, navD);

  beforeEach(async function () {
    await loadFixture(receiptFixture).then((results) => Object.assign(this, results));
    const { accounts, contracts, rr, stable, receipt } = this;

    this.navDate = (await time.latest()) - 3600;
    this.publish = (i, price = navD) =>
      contracts.oracle.connect(accounts.operator).publishPrice(this.navDate + i, price);
    await contracts.oracle.connect(accounts.operator).publishPrice(this.navDate - DAY, navRequest);

    this.salt = randomSalt();
    this.args = [accounts.alice, contracts.token, stable, amount, this.salt].map((x) => x.target ?? x.address ?? x);
    this.id = await rr.hashReceiptId(...this.args);
    // request owned by the contract in Redemption, with the receipt id as salt
    this.v1Args = [rr.target, contracts.token.target, stable.target, amount, this.id];
    this.v1Id = await contracts.redemption.hashRedemptionId(...this.v1Args);

    // 1% cut, applied by the next published NAV
    this.cut = async () => {
      await rr.setReceiptConfig(contracts.token, stable, receipt, contracts.oracle, 100);
      const [, price, , updatedAt] = await contracts.oracle.latestRoundData();
      await contracts.oracle.connect(accounts.operator).publishPrice(updatedAt + 1n, price);
      return (NAV_UNIT * 99n) / 100n;
    };
    this.request = (salt = this.salt) =>
      transferAndCall(contracts.token, accounts.alice)(
        rr,
        amount,
        coder.encode(['address', 'bytes32'], [stable.target, salt])
      );
    this.execute = () => contracts.redemption.connect(accounts.operator).executeRedemption(...this.v1Args, '0x');
    this.settle = (value = proceeds, signer = accounts.operator) =>
      rr.connect(signer).settleReceipt(...this.args, value);
    this.fund = (value = proceeds) => stable.mint(rr, value);
    // owner claim: send back every receiptToken of the request, with the request's amount and salt
    this.claim = (value = minted, signer = accounts.alice) =>
      transferAndCall(receipt, signer)(rr, value, coder.encode(['uint256', 'bytes32'], [amount, this.salt]));
    // bearer path: send receiptTokens with a salt, then execute
    this.initiate = (signer, value, salt) =>
      transferAndCall(receipt, signer)(rr, value, coder.encode(['bytes32'], [salt]));
    this.executeReceipt = (signer, value, salt) => rr.connect(signer).executeReceipt(receipt, value, salt);
  });

  it('post deployment state', async function () {
    await expect(this.rr.redemption()).to.eventually.equal(this.contracts.redemption);
    await expect(this.rr.MIN_DELAY()).to.eventually.equal(BigInt(DAY));
    await expect(this.rr.receiptConfig(this.contracts.token, this.stable)).to.eventually.deep.equal([
      this.receipt.target,
      NAV_UNIT,
      this.contracts.oracle.target,
      0n,
      0n,
    ]);
  });

  describe('request', function () {
    it('opens a request owned by the contract and mints receiptTokens at the latest NAV', async function () {
      const tx = this.request();
      await expect(tx)
        .to.emit(this.rr, 'ReceiptCreated')
        .withArgs(this.id, ...this.args, minted)
        .to.emit(this.contracts.redemption, 'RedemptionInitiated')
        .withArgs(this.v1Id, ...this.v1Args);
      await expect(tx).to.changeTokenBalances(
        this.contracts.token,
        [this.accounts.alice, this.rr, this.contracts.redemption],
        [-amount, 0n, amount]
      );
      await expect(tx).to.changeTokenBalance(this.receipt, this.accounts.alice, minted);

      await expect(this.rr.receipt(this.id)).to.eventually.deep.equal([STATUS.CREATED, minted, 0n]);
      expect((await this.contracts.redemption.details(this.v1Id)).status).to.equal(V1_STATUS.PENDING);
    });

    it('divides by the receipt price', async function () {
      const nav = await this.cut();
      await this.request();
      expect((await this.rr.receipt(this.id)).minted).to.equal((minted * NAV_UNIT) / nav);
    });

    it('rejects an unconfigured pair', async function () {
      const other = await deploy('ERC20DecimalsMock', [18]);
      await expect(
        transferAndCall(this.contracts.token, this.accounts.alice)(
          this.rr,
          amount,
          coder.encode(['address', 'bytes32'], [other.target, this.salt])
        )
      ).to.be.revertedWithCustomError(this.rr, 'ReceiptsDisabled');
    });

    it('rejects a reused salt', async function () {
      await this.request();
      await expect(this.request())
        .to.be.revertedWithCustomError(this.rr, 'InvalidReceiptStatus')
        .withArgs(this.id, STATUS.CREATED);
    });
  });

  describe('settle', function () {
    beforeEach(async function () {
      await this.request();
    });

    it('is restricted', async function () {
      await this.execute();
      await expect(this.settle(proceeds, this.accounts.other)).to.be.revertedWithCustomError(
        this.rr,
        'RestrictedAccess'
      );
    });

    it('needs the request to be executed in Redemption', async function () {
      await expect(this.settle()).to.be.revertedWithCustomError(this.rr, 'RedemptionNotExecuted').withArgs(this.id);
    });

    it('records the amount given by the operator, once', async function () {
      await this.execute();
      await expect(this.settle(0n)).to.be.revertedWithCustomError(this.rr, 'ZeroPayout');
      await expect(this.settle()).to.emit(this.rr, 'ReceiptSettled').withArgs(this.id, proceeds);
      await expect(this.rr.receipt(this.id)).to.eventually.deep.equal([STATUS.SETTLED, minted, proceeds]);
      await expect(this.settle())
        .to.be.revertedWithCustomError(this.rr, 'InvalidReceiptStatus')
        .withArgs(this.id, STATUS.SETTLED);
    });

    it('rejects an unknown receipt', async function () {
      await expect(
        this.rr
          .connect(this.accounts.operator)
          .settleReceipt(this.accounts.alice, this.contracts.token, this.stable, amount, randomSalt(), proceeds)
      ).to.be.revertedWithCustomError(this.rr, 'InvalidReceiptStatus');
    });
  });

  describe('owner claim', function () {
    beforeEach(async function () {
      await this.request();
    });

    it('is closed until the receipt is settled', async function () {
      await this.fund();
      await expect(this.claim())
        .to.be.revertedWithCustomError(this.rr, 'InvalidReceiptStatus')
        .withArgs(this.id, STATUS.CREATED);
      await this.execute();
      await expect(this.claim())
        .to.be.revertedWithCustomError(this.rr, 'InvalidReceiptStatus')
        .withArgs(this.id, STATUS.CREATED);
    });

    describe('settled', function () {
      beforeEach(async function () {
        await this.execute();
        await this.settle();
      });

      it('cannot be claimed before the cash is in the contract', async function () {
        await expect(this.claim()).to.be.revertedWithCustomError(this.stable, 'ERC20InsufficientBalance');
      });

      it('pays the settled amount at once', async function () {
        await this.fund();
        const tx = this.claim();
        await expect(tx).to.emit(this.rr, 'ReceiptClaimed').withArgs(this.id);
        await expect(tx).to.changeTokenBalances(this.stable, [this.accounts.alice, this.rr], [proceeds, -proceeds]);
        await expect(tx).to.changeTokenBalance(this.receipt, this.accounts.alice, -minted);
        await expect(this.receipt.totalSupply()).to.eventually.equal(0n);

        await expect(this.rr.receipt(this.id)).to.eventually.deep.equal([STATUS.CLAIMED, minted, proceeds]);
      });

      it('needs every receiptToken of the request', async function () {
        await this.fund();
        await expect(this.claim(minted - 1n))
          .to.be.revertedWithCustomError(this.rr, 'InvalidReceiptAmount')
          .withArgs(this.id, minted - 1n, minted);
      });

      it('is reserved to the sender of the request', async function () {
        await this.fund();
        await this.receipt.connect(this.accounts.alice).transfer(this.accounts.bruce, minted);
        await expect(this.claim(minted, this.accounts.bruce)).to.be.revertedWithCustomError(
          this.rr,
          'InvalidReceiptStatus'
        );
      });
    });
  });

  describe('bearer path', function () {
    beforeEach(async function () {
      await this.request();
      await this.fund();
      this.half = minted / 2n;
      this.bearerSalt = randomSalt();
      this.bearerId = await this.rr.hashInitiationId(this.accounts.bruce, this.receipt, this.half, this.bearerSalt);
      await this.receipt.connect(this.accounts.alice).transfer(this.accounts.bruce, this.half);

      this.go = () => this.executeReceipt(this.accounts.bruce, this.half, this.bearerSalt);
    });

    it('rejects data of an unknown size', async function () {
      await expect(
        this.receipt.connect(this.accounts.bruce).getFunction('transferAndCall(address,uint256)')(this.rr, this.half)
      ).to.be.revertedWithCustomError(this.rr, 'InvalidData');
    });

    it('initiate locks the receiptTokens and pays nothing', async function () {
      const tx = this.initiate(this.accounts.bruce, this.half, this.bearerSalt);
      await expect(tx)
        .to.emit(this.rr, 'ReceiptInitiated')
        .withArgs(this.bearerId, this.accounts.bruce, this.receipt, this.half, this.bearerSalt);
      await expect(tx).to.changeTokenBalances(this.receipt, [this.accounts.bruce, this.rr], [-this.half, this.half]);
      await expect(tx).to.changeTokenBalance(this.stable, this.accounts.bruce, 0n);
    });

    it('rejects a reused salt while pending', async function () {
      await this.receipt.connect(this.accounts.alice).transfer(this.accounts.bruce, this.half);
      await this.initiate(this.accounts.bruce, this.half, this.bearerSalt);
      await expect(this.initiate(this.accounts.bruce, this.half, this.bearerSalt))
        .to.be.revertedWithCustomError(this.rr, 'AlreadyInitiated')
        .withArgs(this.bearerId);
    });

    describe('initiated', function () {
      beforeEach(async function () {
        await this.initiate(this.accounts.bruce, this.half, this.bearerSalt);
      });

      it('needs the delay', async function () {
        await this.publish(1);
        await expect(this.go()).to.be.revertedWithCustomError(this.rr, 'NotExecutable').withArgs(this.bearerId);
      });

      it('needs a new published NAV', async function () {
        await time.increase(DAY);
        await expect(this.go()).to.be.revertedWithCustomError(this.rr, 'NotExecutable').withArgs(this.bearerId);
      });

      it('is reserved to the wallet that initiated', async function () {
        await this.publish(1);
        await time.increase(DAY);
        await expect(
          this.executeReceipt(this.accounts.alice, this.half, this.bearerSalt)
        ).to.be.revertedWithCustomError(this.rr, 'NotExecutable');
      });

      it('pays at receiptNav after the delay and a new NAV, once', async function () {
        await this.publish(1);
        await time.increase(DAY);

        const tx = this.go();
        await expect(tx).to.emit(this.rr, 'ReceiptExecuted').withArgs(this.bearerId, this.half);
        await expect(tx).to.changeTokenBalances(this.stable, [this.accounts.bruce, this.rr], [this.half, -this.half]);
        await expect(tx).to.changeTokenBalance(this.receipt, this.rr, -this.half);
        await expect(this.receipt.totalSupply()).to.eventually.equal(minted - this.half);

        await expect(this.go()).to.be.revertedWithCustomError(this.rr, 'NotExecutable');
      });

      it('pays at the receipt price of the execution', async function () {
        const nav = await this.cut(); // also publishes a new NAV
        await time.increase(DAY);
        await expect(this.go()).to.changeTokenBalance(this.stable, this.accounts.bruce, (this.half * nav) / NAV_UNIT);
      });

      it('waits for the cash', async function () {
        await this.rr.withdraw(this.stable, this.accounts.admin, proceeds);
        await this.publish(1);
        await time.increase(DAY);
        await expect(this.go()).to.be.revertedWithCustomError(this.stable, 'ERC20InsufficientBalance');
        await this.fund();
        await expect(this.go()).to.changeTokenBalance(this.stable, this.accounts.bruce, this.half);
      });

      it('closes the owner claim of the request', async function () {
        await this.execute();
        await this.settle();
        // the owner no longer holds every receiptToken of the request
        await expect(this.claim()).to.be.revertedWithCustomError(this.receipt, 'ERC20InsufficientBalance');
      });
    });
  });

  describe('admin', function () {
    it('withdraw is restricted', async function () {
      await this.fund();
      await expect(
        this.rr.connect(this.accounts.other).withdraw(this.stable, this.accounts.other, 1n)
      ).to.be.revertedWithCustomError(this.rr, 'RestrictedAccess');
      await expect(this.rr.withdraw(this.stable, this.accounts.admin, proceeds)).to.changeTokenBalance(
        this.stable,
        this.accounts.admin,
        proceeds
      );
    });

    it('recovers fund tokens refunded by a request canceled in Redemption', async function () {
      await this.request();
      await time.increase(14 * DAY);
      await expect(this.contracts.redemption.cancelRedemption(...this.v1Args)).to.changeTokenBalance(
        this.contracts.token,
        this.rr,
        amount
      );
      await expect(this.settle()).to.be.revertedWithCustomError(this.rr, 'RedemptionNotExecuted');
      await expect(this.rr.withdraw(this.contracts.token, this.accounts.alice, amount)).to.changeTokenBalance(
        this.contracts.token,
        this.accounts.alice,
        amount
      );
    });

    it('receiptToken is locked once set', async function () {
      const other = await deploy('ERC20DecimalsMock', [18]);
      await expect(this.rr.setReceiptConfig(this.contracts.token, this.stable, other, this.contracts.oracle, 0))
        .to.be.revertedWithCustomError(this.rr, 'ReceiptTokenLocked')
        .withArgs(this.contracts.token, this.stable, this.receipt);
      await expect(this.rr.setReceiptConfig(this.contracts.token, this.stable, this.receipt, this.contracts.oracle, 0))
        .to.not.be.reverted;
    });

    it('a receiptToken cannot serve two pairs', async function () {
      const other = await deploy('ERC20DecimalsMock', [18]);
      await expect(this.rr.setReceiptConfig(this.contracts.token, other, this.receipt, this.contracts.oracle, 0))
        .to.be.revertedWithCustomError(this.rr, 'ReceiptTokenLocked')
        .withArgs(this.contracts.token, this.stable, this.receipt);
    });

    it('receiptNav is cut at each published NAV', async function () {
      const { rr, stable, receipt } = this;
      const { token, oracle } = this.contracts;

      await expect(rr.setReceiptConfig(token, stable, receipt, oracle, 10_000))
        .to.be.revertedWithCustomError(rr, 'InvalidCutBps')
        .withArgs(10_000);

      await this.publish(1);
      await expect(rr.receiptNav(token, stable)).to.eventually.equal(NAV_UNIT);

      await rr.setReceiptConfig(token, stable, receipt, oracle, 10);
      for (const i of [2, 3, 4]) await this.publish(i);
      const nav = (NAV_UNIT * 999n ** 3n) / 1000n ** 3n;
      await expect(rr.receiptNav(token, stable)).to.eventually.equal(nav);

      // republishing the same NAV date is not a new cut
      await this.publish(4);
      await expect(rr.receiptNav(token, stable)).to.eventually.equal(nav);

      // a rate change keeps the cuts already applied
      await rr.setReceiptConfig(token, stable, receipt, oracle, 0);
      await this.publish(5);
      await expect(rr.receiptNav(token, stable)).to.eventually.equal(nav);
    });
  });
});
