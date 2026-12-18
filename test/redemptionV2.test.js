const { expect } = require('chai');
const { ethers } = require('hardhat');
const { loadFixture, time } = require('@nomicfoundation/hardhat-network-helpers');
const { deploy, deployUpgradeable } = require('@amxx/hre/scripts');
const { Enum } = require('./helpers');
const { fixture } = require('./fixtures');

const STATUS = Enum('NULL', 'PENDING', 'EXECUTED', 'CANCELED', 'CLAIMED');

const NAV_UNIT = 10n ** 18n;
const formatToken = (value) => ethers.parseUnits(value, 5);
const formatPrice = (value) => ethers.parseUnits(value, 6);
const tokenToStable = (amount, price) => (amount * price * 10n ** 18n) / 10n ** 11n; // 11 = 5 (token) + 6 (oracle)
const randomSalt = () => ethers.hexlify(ethers.randomBytes(32));
const coder = ethers.AbiCoder.defaultAbiCoder();

async function v2Fixture() {
  const base = await fixture();
  const { accounts, contracts, IDS } = base;

  const v2 = await deployUpgradeable('RedemptionV2', 'uups', [], {
    constructorArgs: [contracts.manager.target],
    initializer: false,
  });
  const receipt = await deployUpgradeable('Token', 'uups', ['Receipt EUTB/EURCV', 'rEUTB', 18], {
    constructorArgs: [contracts.manager.target, contracts.forwarder.target],
  });
  const stable = await deploy('ERC20DecimalsMock', [18]);

  const selector = (contract, fn) => contract.interface.getFunction(fn).selector;
  await contracts.manager.addGroup(v2, IDS.burner);
  await contracts.manager.addGroup(v2, IDS.whitelisted);
  await contracts.manager.setRequirements(
    receipt,
    [selector(receipt, 'mint'), selector(receipt, 'burn')],
    [IDS.burner]
  );
  await contracts.manager.setRequirements(receipt, [selector(receipt, 'transfer')], [IDS.whitelisted]);
  await contracts.manager.setRequirements(
    v2,
    ['executeRedemption'].map((fn) => selector(v2, fn)),
    [IDS['operator-daily']]
  );

  await v2.registerOutput(contracts.token, stable, true);
  await contracts.oracle.connect(accounts.operator).publishPrice(1, formatPrice('1'));
  await v2.setReceiptConfig(contracts.token, stable, receipt, contracts.oracle, 0);
  await contracts.token.mint(accounts.alice, formatToken('10000'));

  return { ...base, v2, receipt, stable };
}

describe('RedemptionV2', function () {
  const amount = formatToken('1000.12345');
  const navRequest = formatPrice('1.0321');
  const navD = formatPrice('1.0324');
  const estimate = tokenToStable(amount, navRequest);
  const proceeds = tokenToStable(amount, navD);

  beforeEach(async function () {
    await loadFixture(v2Fixture).then((results) => Object.assign(this, results));
    const { accounts, contracts, v2, stable } = this;

    this.navDate = (await time.latest()) - 3600;
    await contracts.oracle.connect(accounts.operator).publishPrice(this.navDate - 86400, navRequest);

    this.salt = randomSalt();
    this.args = [accounts.alice, contracts.token, stable, amount, this.salt].map((x) => x.target ?? x.address ?? x);
    this.id = await v2.hashRedemptionId(...this.args);

    // 1% cut, applied by the next published NAV
    this.cut = async () => {
      await v2.setReceiptConfig(contracts.token, stable, this.receipt, contracts.oracle, 100);
      const [, price, , updatedAt] = await contracts.oracle.latestRoundData();
      await contracts.oracle.connect(accounts.operator).publishPrice(updatedAt + 1n, price);
      return (NAV_UNIT * 99n) / 100n;
    };
    this.request = (withReceipt, salt = this.salt) =>
      contracts.token.connect(accounts.alice).getFunction('transferAndCall(address,uint256,bytes)')(
        v2,
        amount,
        withReceipt
          ? coder.encode(['address', 'bytes32', 'bool'], [stable.target, salt, true])
          : coder.encode(['address', 'bytes32'], [stable.target, salt])
      );
    this.execute = async (price = navD) => {
      await contracts.oracle.connect(accounts.operator).publishPrice(this.navDate, price);
      return v2.connect(accounts.operator).executeRedemption(...this.args, '0x');
    };
    this.fund = (value = proceeds) => stable.mint(v2, value);
    // owner claim: send back every receiptToken of the order, with the order's amount and salt
    this.claim = (value = estimate) =>
      this.receipt.connect(accounts.alice).getFunction('transferAndCall(address,uint256,bytes)')(
        v2,
        value,
        coder.encode(['uint256', 'bytes32'], [amount, this.salt])
      );
    // bearer claim: send receiptTokens with no data
    this.redeem = (signer, value) =>
      this.receipt.connect(signer).getFunction('transferAndCall(address,uint256)')(v2, value);
  });

  it('post deployment state', async function () {
    await expect(this.v2.MAX_DELAY()).to.eventually.equal(14n * 86400n);
    await expect(this.v2.outputsFor(this.contracts.token)).to.eventually.deep.equal([this.stable.target]);
    await expect(this.v2.receiptConfig(this.contracts.token, this.stable)).to.eventually.deep.equal([
      this.receipt.target,
      NAV_UNIT,
      this.contracts.oracle.target,
      0n,
      0n,
    ]);
  });

  describe('V1 flow', function () {
    it('request and execute without receipt', async function () {
      await expect(this.request(false))
        .to.emit(this.v2, 'RedemptionInitiated')
        .withArgs(this.id, ...this.args);

      const tx = this.execute();
      await expect(tx)
        .to.emit(this.v2, 'RedemptionExecuted')
        .withArgs(this.id, '0x')
        .to.not.emit(this.v2, 'ReceiptPriced');
      await expect(tx).to.changeTokenBalance(this.contracts.token, this.v2, -amount);

      expect((await this.v2.details(this.id)).status).to.equal(STATUS.EXECUTED);
      expect((await this.v2.receipts(this.id)).minted).to.equal(0n);
      await expect(this.claim(0n)).to.be.revertedWithCustomError(this.v2, 'ZeroPayout');
    });

    it('the owner can cancel at any time', async function () {
      await this.request(false);
      await expect(this.v2.cancelRedemption(...this.args)).to.be.revertedWith('Deadline not passed');

      const tx = this.v2.connect(this.accounts.alice).cancelRedemption(...this.args);
      await expect(tx).to.emit(this.v2, 'RedemptionCanceled').withArgs(this.id);
      await expect(tx).to.changeTokenBalance(this.contracts.token, this.accounts.alice, amount);
      await expect(this.execute()).to.be.revertedWith('Operation is not pending');
    });

    it('cancel after deadline refunds', async function () {
      await this.request(false);
      await time.increase(14 * 86400);
      await expect(this.v2.cancelRedemption(...this.args)).to.changeTokenBalance(
        this.contracts.token,
        this.accounts.alice,
        amount
      );
    });
  });

  describe('receipt flow', function () {
    beforeEach(async function () {
      this.minted = estimate; // receiptNav = 1
    });

    it('mints receiptTokens at the latest NAV', async function () {
      const tx = this.request(true);
      await expect(tx).to.emit(this.receipt, 'Transfer').withArgs(ethers.ZeroAddress, this.accounts.alice, this.minted);
      await expect(tx).to.emit(this.v2, 'ReceiptCreated').withArgs(this.id, this.minted);
      await expect(tx).to.changeTokenBalance(this.receipt, this.accounts.alice, this.minted);
    });

    it('divides by the receipt price', async function () {
      const nav = await this.cut();
      await this.request(true);
      expect((await this.v2.receipts(this.id)).minted).to.equal((estimate * NAV_UNIT) / nav);
    });

    it('rejects receipts on an unconfigured pair', async function () {
      const other = await deploy('ERC20DecimalsMock', [18]);
      await this.v2.registerOutput(this.contracts.token, other, true);
      await expect(
        this.contracts.token.connect(this.accounts.alice).getFunction('transferAndCall(address,uint256,bytes)')(
          this.v2,
          amount,
          coder.encode(['address', 'bytes32', 'bool'], [other.target, this.salt, true])
        )
      ).to.be.revertedWithCustomError(this.v2, 'ReceiptsDisabled');
    });

    it('stays executable after the deadline', async function () {
      await this.request(true);
      await time.increase(14 * 86400);
      await expect(this.execute()).to.emit(this.v2, 'RedemptionExecuted');
    });

    it('cannot be canceled', async function () {
      await this.request(true);
      await time.increase(14 * 86400);
      await expect(this.v2.cancelRedemption(...this.args))
        .to.be.revertedWithCustomError(this.v2, 'ReceiptNotCancelable')
        .withArgs(this.id);
    });

    describe('executed', function () {
      beforeEach(async function () {
        await this.request(true);
        this.executeTx = await this.execute();
      });

      it('records proceeds at NAV D', async function () {
        await expect(this.executeTx).to.emit(this.v2, 'ReceiptPriced').withArgs(this.id, proceeds);
        await expect(this.v2.receipts(this.id)).to.eventually.deep.equal([this.minted, proceeds]);
      });

      it('cannot be claimed before the cash is in the contract', async function () {
        await expect(this.claim()).to.be.revertedWithCustomError(this.stable, 'ERC20InsufficientBalance');
      });

      describe('funded', function () {
        beforeEach(async function () {
          await this.fund();
        });

        it('admin can withdraw anything', async function () {
          await expect(
            this.v2.connect(this.accounts.other).withdraw(this.stable, this.accounts.other, 1n)
          ).to.be.revertedWithCustomError(this.v2, 'RestrictedAccess');
          await expect(this.v2.withdraw(this.stable, this.accounts.admin, proceeds)).to.changeTokenBalance(
            this.stable,
            this.accounts.admin,
            proceeds
          );
        });

        it('owner claim pays the exact proceeds', async function () {
          const tx = this.claim();
          await expect(tx).to.emit(this.v2, 'ReceiptClaimed').withArgs(this.id);
          await expect(tx).to.changeTokenBalances(this.stable, [this.accounts.alice, this.v2], [proceeds, -proceeds]);
          await expect(tx).to.changeTokenBalance(this.receipt, this.accounts.alice, -this.minted);

          expect((await this.v2.details(this.id)).status).to.equal(STATUS.CLAIMED);
          await expect(this.stable.balanceOf(this.v2)).to.eventually.equal(0n);
          await expect(this.claim(0n)).to.be.revertedWith('Operation is not executed');
        });

        it('bearer redeems from the pool at receiptNav', async function () {
          const half = this.minted / 2n;
          const nav = await this.cut();
          const bearerPaid = (half * nav) / NAV_UNIT;
          const redeem = (value) => this.redeem(this.accounts.bruce, value);

          await this.receipt.connect(this.accounts.alice).transfer(this.accounts.bruce, half);
          // 1 wei at 0.99 rounds down to nothing
          await expect(redeem(1n)).to.be.revertedWithCustomError(this.v2, 'ZeroPayout');

          const tx = redeem(half);
          await expect(tx)
            .to.emit(this.v2, 'ReceiptRedeemed')
            .withArgs(this.contracts.token, this.stable, this.accounts.bruce, half, bearerPaid);
          await expect(tx).to.changeTokenBalance(this.stable, this.accounts.bruce, bearerPaid);
          await expect(tx).to.changeTokenBalance(this.receipt, this.accounts.bruce, -half);
          await expect(this.stable.balanceOf(this.v2)).to.eventually.equal(proceeds - bearerPaid);

          // the owner no longer holds every receiptToken of the order, so the exact claim is closed
          await expect(this.claim()).to.be.revertedWithCustomError(this.receipt, 'ERC20InsufficientBalance');
          expect((await this.v2.details(this.id)).status).to.equal(STATUS.EXECUTED);
        });
      });
    });
  });

  describe('admin', function () {
    it('receiptToken is locked once set', async function () {
      const other = await deploy('ERC20DecimalsMock', [18]);
      await expect(this.v2.setReceiptConfig(this.contracts.token, this.stable, other, this.contracts.oracle, 0))
        .to.be.revertedWithCustomError(this.v2, 'ReceiptTokenLocked')
        .withArgs(this.contracts.token, this.stable, this.receipt);
      await expect(this.v2.setReceiptConfig(this.contracts.token, this.stable, this.receipt, this.contracts.oracle, 0))
        .to.not.be.reverted;
    });

    it('receiptNav is cut at each published NAV', async function () {
      const { v2, stable, receipt } = this;
      const { token, oracle } = this.contracts;
      const publish = (i) => oracle.connect(this.accounts.operator).publishPrice(this.navDate + i, navD);

      await expect(v2.setReceiptConfig(token, stable, receipt, oracle, 10_000))
        .to.be.revertedWithCustomError(v2, 'InvalidCutBps')
        .withArgs(10_000);

      await publish(1);
      await expect(v2.receiptNav(token, stable)).to.eventually.equal(NAV_UNIT);

      await v2.setReceiptConfig(token, stable, receipt, oracle, 10);
      for (const i of [2, 3, 4]) await publish(i);
      const nav = (NAV_UNIT * 999n ** 3n) / 1000n ** 3n;
      await expect(v2.receiptNav(token, stable)).to.eventually.equal(nav);

      // republishing the same NAV date is not a new cut
      await publish(4);
      await expect(v2.receiptNav(token, stable)).to.eventually.equal(nav);

      // a rate change keeps the cuts already applied
      await v2.setReceiptConfig(token, stable, receipt, oracle, 0);
      await publish(5);
      await expect(v2.receiptNav(token, stable)).to.eventually.equal(nav);
    });

    it('owner claim needs every receiptToken of the order', async function () {
      await this.request(true);
      await this.execute();
      await this.fund();
      await expect(this.claim(estimate - 1n))
        .to.be.revertedWithCustomError(this.v2, 'InvalidReceiptAmount')
        .withArgs(this.id, estimate - 1n, estimate);
    });

    it('a receiptToken cannot serve two pairs', async function () {
      const other = await deploy('ERC20DecimalsMock', [18]);
      await expect(this.v2.setReceiptConfig(this.contracts.token, other, this.receipt, this.contracts.oracle, 0))
        .to.be.revertedWithCustomError(this.v2, 'ReceiptTokenLocked')
        .withArgs(this.contracts.token, this.stable, this.receipt);
    });

    it('the pool cannot pay more than it holds when the NAV falls further than the cuts', async function () {
      await this.request(true);
      await this.execute(formatPrice('1.0000'));
      await this.fund(tokenToStable(amount, formatPrice('1.0000')));

      await expect(this.redeem(this.accounts.alice, estimate)).to.be.revertedWithCustomError(
        this.stable,
        'ERC20InsufficientBalance'
      );
    });
  });
});
