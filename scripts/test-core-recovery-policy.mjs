import assert from 'node:assert/strict'
import {
  isRuntimeOwner,
  shouldClearVpnDesired,
  shouldRestoreTun,
  isCoreFullyAlive,
  shouldConfirmCoreDeath,
} from '../proxy_core/src/main/ets/rpc/CoreRecoveryPolicy.ts'

assert.equal(isRuntimeOwner('2', '1', '1'), false)
assert.equal(isRuntimeOwner('1', '1', '1'), true)
assert.equal(isRuntimeOwner('', '1', '1'), true)
assert.equal(isRuntimeOwner('', '2', '1'), false)
assert.equal(isRuntimeOwner('', '', '1'), true)

assert.equal(shouldClearVpnDesired(true, false), true)
assert.equal(shouldClearVpnDesired(true, true), false)
assert.equal(shouldClearVpnDesired(false, false), false)

assert.equal(shouldRestoreTun(true, false), true)
assert.equal(shouldRestoreTun(false, true), true)
assert.equal(shouldRestoreTun(true, true), true)
assert.equal(shouldRestoreTun(false, false), false)

assert.equal(isCoreFullyAlive(true, true), true)
assert.equal(isCoreFullyAlive(true, false), false)
assert.equal(isCoreFullyAlive(false, true), false)

assert.equal(shouldConfirmCoreDeath(1), false)
assert.equal(shouldConfirmCoreDeath(2), false)
assert.equal(shouldConfirmCoreDeath(3), true)
assert.equal(shouldConfirmCoreDeath(4), true)

console.log('core recovery policy tests passed')
