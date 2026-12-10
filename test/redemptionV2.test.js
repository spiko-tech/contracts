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
    ['executeRedemption', 'markFunded', 'cutReceiptNav'].map((fn) => selector(v2, fn)),
    [IDS['operator-daily']]
  );

  await v2.registerOutput(contracts.token, stable, true);
  await v2.setReceiptConfig(contracts.token, stable, receipt, contracts.oracle);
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
    this.fund = async (value = proceeds) => {
      await stable.mint(v2, value);
      return v2.connect(accounts.operator).markFunded(contracts.token, stable, this.navDate);
    };
  });

  it('post deployment state', async function () {
    await expect(this.v2.MAX_DELAY()).to.eventually.equal(14n * 86400n);
    await expect(this.v2.outputsFor(this.contracts.token)).to.eventually.deep.equal([this.stable.target]);
    await expect(this.v2.receiptConfig(this.contracts.token, this.stable)).to.eventually.deep.equal([
      this.receipt.target,
      NAV_UNIT,
      this.contracts.oracle.target,
      18n,
      11n,
    ]);
  });

  describe('V1 flow', function () {
    it('request and execute without receipt', async function () {
      await expect(this.request(false))
        .to.emit(this.v2, 'RedemptionInitiated')
        .withArgs(this.id, ...this.args)
        .to.not.emit(this.v2, 'ReceiptMinted');

      const tx = this.execute();
      await expect(tx).to.emit(this.v2, 'RedemptionExecuted').withArgs(this.id, '0x');
      await expect(tx).to.changeTokenBalance(this.contracts.token, this.v2, -amount);

      expect((await this.v2.details(this.id)).status).to.equal(STATUS.EXECUTED);
      expect((await this.v2.receipts(this.id)).minted).to.equal(0n);
      await expect(this.v2.batches(this.contracts.token, this.stable, this.navDate)).to.eventually.deep.equal([0n, 0n]);
      await expect(this.v2.claim(this.contracts.token, this.stable, amount, this.salt)).to.be.revertedWith(
        'Operation is not executed'
      );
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
      await expect(tx).to.emit(this.v2, 'ReceiptMinted').withArgs(this.id, this.accounts.alice, this.minted);
      await expect(tx).to.changeTokenBalance(this.receipt, this.accounts.alice, this.minted);
    });

    it('divides by the receipt price', async function () {
      const nav = (NAV_UNIT * 99n) / 100n;
      await this.v2.connect(this.accounts.operator).cutReceiptNav(this.contracts.token, this.stable, nav);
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

    it('cancel reverts while the receiptTokens are away', async function () {
      await this.request(true);
      await this.receipt.connect(this.accounts.alice).transfer(this.accounts.bruce, 1n);
      await time.increase(14 * 86400);
      await expect(this.v2.cancelRedemption(...this.args)).to.be.reverted;
    });

    it('cancel burns the receiptTokens', async function () {
      await this.request(true);
      await time.increase(14 * 86400);
      const tx = this.v2.cancelRedemption(...this.args);
      await expect(tx).to.changeTokenBalance(this.receipt, this.accounts.alice, -this.minted);
      await expect(tx).to.changeTokenBalance(this.contracts.token, this.accounts.alice, amount);
    });

    describe('executed', function () {
      beforeEach(async function () {
        await this.request(true);
        await this.execute();
      });

      it('records proceeds at NAV D in the batch', async function () {
        const receipt = await this.v2.receipts(this.id);
        expect(receipt.proceeds).to.equal(proceeds);
        expect(receipt.navDate).to.equal(this.navDate);
        await expect(this.v2.batches(this.contracts.token, this.stable, this.navDate)).to.eventually.deep.equal([
          proceeds,
          0n,
        ]);
      });

      it('cannot be claimed before funding', async function () {
        await expect(
          this.v2.connect(this.accounts.alice).claim(this.contracts.token, this.stable, amount, this.salt)
        ).to.be.revertedWithCustomError(this.v2, 'BatchNotFunded');
      });

      it('markFunded checks the balance', async function () {
        await expect(
          this.v2.connect(this.accounts.operator).markFunded(this.contracts.token, this.stable, this.navDate)
        ).to.be.revertedWithCustomError(this.v2, 'InsufficientFunds');
        await expect(
          this.v2.connect(this.accounts.operator).markFunded(this.contracts.token, this.stable, this.navDate - 1)
        ).to.be.revertedWithCustomError(this.v2, 'EmptyBatch');
        await expect(
          this.v2.connect(this.accounts.other).markFunded(this.contracts.token, this.stable, this.navDate)
        ).to.be.revertedWithCustomError(this.v2, 'RestrictedAccess');
      });

      describe('funded', function () {
        beforeEach(async function () {
          await expect(this.fund())
            .to.emit(this.v2, 'BatchFunded')
            .withArgs(this.contracts.token, this.stable, this.navDate, proceeds);
        });

        it('withdraw only releases funds above reserved', async function () {
          await this.stable.mint(this.v2, 7n);
          await expect(this.v2.withdraw(this.stable, this.accounts.admin, 8n)).to.be.revertedWithCustomError(
            this.v2,
            'InsufficientFunds'
          );
          await expect(this.v2.withdraw(this.stable, this.accounts.admin, 7n)).to.changeTokenBalance(
            this.stable,
            this.accounts.admin,
            7n
          );
        });

        it('locks the batch', async function () {
          await expect(this.v2.reserved(this.stable)).to.eventually.equal(proceeds);
          await expect(
            this.v2.connect(this.accounts.operator).markFunded(this.contracts.token, this.stable, this.navDate)
          ).to.be.revertedWithCustomError(this.v2, 'BatchAlreadyFunded');
        });

        it('owner claim pays the exact proceeds', async function () {
          const tx = this.v2.connect(this.accounts.alice).claim(this.contracts.token, this.stable, amount, this.salt);
          await expect(tx)
            .to.emit(this.v2, 'RedemptionClaimed')
            .withArgs(this.id, this.accounts.alice, this.minted, proceeds);
          await expect(tx).to.changeTokenBalances(this.stable, [this.accounts.alice, this.v2], [proceeds, -proceeds]);
          await expect(tx).to.changeTokenBalance(this.receipt, this.accounts.alice, -this.minted);

          expect((await this.v2.details(this.id)).status).to.equal(STATUS.CLAIMED);
          await expect(this.v2.reserved(this.stable)).to.eventually.equal(0n);
          await expect(
            this.v2.connect(this.accounts.alice).claim(this.contracts.token, this.stable, amount, this.salt)
          ).to.be.revertedWith('Operation is not executed');
        });

        it('bearer claims at receiptNav, owner gets the rest', async function () {
          const half = this.minted / 2n;
          const nav = (NAV_UNIT * 99n) / 100n;
          const bearerPaid = (half * nav) / NAV_UNIT;

          await this.receipt.connect(this.accounts.alice).transfer(this.accounts.bruce, half);
          await this.v2.connect(this.accounts.operator).cutReceiptNav(this.contracts.token, this.stable, nav);

          await expect(
            this.v2.connect(this.accounts.bruce).claimAtReceiptNav(...this.args, half)
          ).to.be.revertedWithCustomError(this.v2, 'BatchNotFunded');
          await time.increase(await this.v2.OWNER_CLAIM_PERIOD());
          // 1 wei at 0.99 rounds down to nothing
          await expect(this.v2.connect(this.accounts.bruce).claimAtReceiptNav(...this.args, 1n))
            .to.be.revertedWithCustomError(this.v2, 'ZeroPayout')
            .withArgs(this.id);

          const bearerTx = this.v2.connect(this.accounts.bruce).claimAtReceiptNav(...this.args, half);
          await expect(bearerTx)
            .to.emit(this.v2, 'RedemptionClaimed')
            .withArgs(this.id, this.accounts.bruce, half, bearerPaid);
          await expect(bearerTx).to.changeTokenBalance(this.stable, this.accounts.bruce, bearerPaid);
          expect((await this.v2.details(this.id)).status).to.equal(STATUS.EXECUTED);

          await expect(
            this.v2.connect(this.accounts.bruce).claimAtReceiptNav(...this.args, this.minted)
          ).to.be.revertedWithCustomError(this.v2, 'ReceiptAmountExceeded');

          const ownerTx = this.v2
            .connect(this.accounts.alice)
            .claim(this.contracts.token, this.stable, amount, this.salt);
          await expect(ownerTx).to.changeTokenBalance(this.stable, this.accounts.alice, proceeds - bearerPaid);
          await expect(ownerTx).to.changeTokenBalance(this.receipt, this.accounts.alice, -(this.minted - half));

          await expect(this.receipt.totalSupply()).to.eventually.equal(0n);
          await expect(this.v2.reserved(this.stable)).to.eventually.equal(0n);
          await expect(this.stable.balanceOf(this.v2)).to.eventually.equal(0n);
        });
      });
    });
  });

  describe('admin', function () {
    it('receiptToken is locked once set', async function () {
      const other = await deploy('ERC20DecimalsMock', [18]);
      await expect(this.v2.setReceiptConfig(this.contracts.token, this.stable, other, this.contracts.oracle))
        .to.be.revertedWithCustomError(this.v2, 'ReceiptTokenLocked')
        .withArgs(this.contracts.token, this.stable, this.receipt);
      await expect(this.v2.setReceiptConfig(this.contracts.token, this.stable, this.receipt, this.contracts.oracle)).to
        .not.be.reverted;
    });

    it('receiptNav only goes down and stays positive', async function () {
      const cut = (nav) =>
        this.v2.connect(this.accounts.operator).cutReceiptNav(this.contracts.token, this.stable, nav);
      await expect(cut(NAV_UNIT + 1n)).to.be.revertedWithCustomError(this.v2, 'InvalidReceiptNav');
      await expect(cut(0n)).to.be.revertedWithCustomError(this.v2, 'InvalidReceiptNav');
      await expect(cut(NAV_UNIT / 2n))
        .to.emit(this.v2, 'ReceiptNavCut')
        .withArgs(this.contracts.token, this.stable, NAV_UNIT / 2n);
      await expect(this.v2.receiptNav(this.contracts.token, this.stable)).to.eventually.equal(NAV_UNIT / 2n);
    });

    it('execution after funding of the same NAV date is rejected', async function () {
      await this.request(true);
      await this.execute();
      await this.fund();

      const salt = randomSalt();
      await this.request(true, salt);
      const args = [...this.args.slice(0, 4), salt];
      await expect(
        this.v2.connect(this.accounts.operator).executeRedemption(...args, '0x')
      ).to.be.revertedWithCustomError(this.v2, 'BatchAlreadyFunded');
    });

    it('bearer payout is capped at the order proceeds when the NAV falls', async function () {
      const lowNav = formatPrice('1.0000');
      const lowProceeds = tokenToStable(amount, lowNav);
      const minted = estimate;

      await this.request(true);
      await this.execute(lowNav);
      await this.fund(lowProceeds);
      await this.receipt.connect(this.accounts.alice).transfer(this.accounts.bruce, minted);
      await time.increase(await this.v2.OWNER_CLAIM_PERIOD());

      await expect(this.v2.connect(this.accounts.bruce).claimAtReceiptNav(...this.args, minted))
        .to.emit(this.v2, 'RedemptionClaimed')
        .withArgs(this.id, this.accounts.bruce, minted, lowProceeds);

      const tx = this.v2.connect(this.accounts.alice).claim(this.contracts.token, this.stable, amount, this.salt);
      await expect(tx).to.emit(this.v2, 'RedemptionClaimed').withArgs(this.id, this.accounts.alice, 0n, 0n);
      await expect(this.v2.reserved(this.stable)).to.eventually.equal(0n);
    });
  });
});
