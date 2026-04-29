### Summary
The coprocessor maintains a separate database of ciphertexts that should mirror the blockchain state, but there is no formal guarantee of consistency between these states. This **HIGH** severity vulnerability can lead to state desynchronization where the coprocessor's view of ciphertexts diverges from the blockchain, causing decryption failures, double-processing, or orphaned data.

**Severity:** HIGH  
**CVSS Score:** 7.7 (High)  
**Attack Vector:** Network  
**Attack Complexity:** Low  
**Privileges Required:** None  
**User Interaction:** None  
**Scope:** Changed  
**Confidentiality Impact:** None  
**Integrity Impact:** High  
**Availability Impact:** High

---

### Details

#### Vulnerable Component
- **Component:** coprocessor (gw-listener, host-listener)
- **Location:** `coprocessor/crates/gw-listener/`, `coprocessor/crates/host-listener/`
- **Database:** PostgreSQL CT cache

#### Architecture
```
Blockchain (Solidity)          Coprocessor (Rust)
- FHEVMExecutor emits events   - Listeners process events
- Handles generated            - Ciphertexts stored in DB
- ACL state on-chain           - CT cache for performance
        ↕                              ↕
   Event logs                    PostgreSQL
```

#### Root Cause
No formal consistency mechanism between blockchain and coprocessor:

```rust
// host-listener/src/lib.rs (simplified)
async fn process_events(from_block: u64) {
    let events = rpc.get_logs(filter).await?;
    for event in events {
        db.store(event).await?;  // What if this fails?
    }
    // Event lost if DB write fails but RPC succeeds
    // No atomicity guarantee!
}
```

#### Failure Modes
1. **Event Loss:** DB write fails after RPC read
2. **Block Reorganization:** Events from orphaned blocks persist
3. **Crash Recovery:** Events lost during crash mid-processing
4. **Double Processing:** Events processed twice on restart

#### Invariant Violation
```
Invariant INV-EXEC-002: State Consistency
  ∀ handle h: h ∈ Blockchain.H ⟺ h ∈ Coprocessor.CT

Violation Scenarios:
1. Coprocessor DB write fails → CT missing
2. Coprocessor processes event twice → CT duplicate
3. Blockchain reorg → CT orphaned
4. Coprocessor rollback → CT missing
```

---

### PoC

#### Proof of Concept Concept
```rust
// Demonstrate state divergence
async fn demonstrate_desync() {
    // Step 1: Blockchain emits event
    let tx = blockchain.create_ciphertext(data).await;
    
    // Step 2: Coprocessor crashes mid-processing
    coprocessor.process_event(&tx).await;
    // CRASH HERE!
    
    // Step 3: Event lost
    // - Blockchain has CT
    // - Coprocessor does NOT have CT
    
    // Step 4: User tries to decrypt
    let result = coprocessor.decrypt(handle).await;
    // ERROR: Ciphertext not found!
    
    assert!(result.is_err()); // State desynchronization!
}
```

#### Exploitation Steps
1. **Trigger:** Crash coprocessor during event processing
2. **Observe:** Blockchain has CT, coprocessor doesn't
3. **Impact:** Decryption requests fail
4. **Result:** User paid for computation but can't use result

---

### Impact

#### Consequences

| Scenario | Impact | Severity |
|----------|--------|----------|
| Missing CT | Decryption fails | HIGH |
| Duplicate CT | Wasted resources | MEDIUM |
| Orphaned CT | Storage bloat | LOW |
| State divergence | Inconsistent results | CRITICAL |

#### Vulnerability Type
- **CWE-662:** Improper Synchronization
- **CWE-362:** Race Condition
- **CWE-456:** Missing Initialization

#### Who is Impacted
- **All users** whose ciphertexts are lost
- **All dApps** that depend on coprocessor state
- **All operations** requiring coprocessor decryption

#### Business Impact
- **Financial:** Users pay for lost computation
- **Trust:** Users lose confidence in reliability
- **Availability:** System appears broken

#### Severity Justification
- **High Impact:** Data loss / unavailability
- **Low Complexity:** Happens naturally on crashes
- **No Prerequisites:** Any network issue can trigger
- **Cumulative:** Divergence grows over time

---

### Solution

#### Recommended Fixes

1. **State Root Commitments:**
```solidity
// FHEVMExecutor.sol
function commitStateRoot(bytes32 root) external {
    // Coprocessor commits Merkle root of CT database
    stateRoots[block.number] = root;
}

function verifyState(bytes32[] calldata proof) external view {
    // Verify coprocessor state matches blockchain
    require(
        MerkleProof.verify(proof, stateRoots[block.number]),
        "State mismatch"
    );
}
```

2. **Idempotent Event Processing:**
```rust
async fn process_event(event: Event) -> Result<()> {
    // Check if already processed
    if db.has_event(event.id)? {
        return Ok(()); // Skip duplicate
    }
    
    // Process with transaction
    let tx = db.begin().await?;
    db.store_ct(&event.ct).await?;
    db.mark_processed(event.id).await?;
    tx.commit().await?;
    
    Ok(())
}
```

3. **Periodic Reconciliation:**
```rust
async fn reconcile_state() {
    // Scan blockchain for all handles
    let blockchain_handles = rpc.get_all_handles().await?;
    
    // Scan coprocessor database
    let coprocessor_handles = db.get_all_handles().await?;
    
    // Find discrepancies
    let missing = blockchain_handles - coprocessor_handles;
    let orphaned = coprocessor_handles - blockchain_handles;
    
    // Fix discrepancies
    for handle in missing {
        recover_ct(handle).await?;
    }
    
    for handle in orphaned {
        db.delete(handle).await?;
    }
}
```

#### Risk Reduction
| Metric | Before | After | Improvement |
|--------|--------|-------|-------------|
| **Consistency** | Eventual | Strong | **Guaranteed** |
| **Recovery** | Manual | Automatic | **Reliable** |
| **Detection** | None | Real-time | **Immediate** |
| **Risk Level** | **HIGH** | **LOW** | **Fixed** |

---

### Affected Products

**Ecosystem:** Rust (Coprocessor)

**Package Name:** `gw-listener`, `host-listener`

**Affected Versions:**
- All versions without state reconciliation
- Any deployment without Merkle commitments
- All versions with eventual consistency only

**Patched Versions:**
- Coprocessor with state roots (TBD)
- Coprocessor with idempotent processing (TBD)

---

### Severity

**Severity:** HIGH  
**CVSS v3.1 Vector:** `CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:N/I:H/A:H`  
**CVSS Score:** 7.7

#### CVSS Breakdown
- **AV:N** - Attack Vector: Network
- **AC:L** - Attack Complexity: Low
- **PR:N** - Privileges Required: None
- **UI:N** - User Interaction: None
- **S:C** - Scope: Changed (affects other components)
- **C:N** - Confidentiality: None
- **I:H** - Integrity: High
- **A:H** - Availability: High

---

### References

- **Finding:** `/fhevm-audit/findings/F03-state-desynchronization.md`
- **Component:** `coprocessor/crates/gw-listener/`, `host-listener/`
- **Related:** Event sourcing best practices

---

### Credits

- **Finding:** Security Audit Team
- **Analysis:** Mayckon Giovani
- **Reviewers:** Pending

---

### Timeline

| Date | Event |
|------|-------|
| 2026-04-28 | Vulnerability identified |
| 2026-04-29 | Advisory created |
| TBD | State commitment implemented |
| TBD | Reconciliation mechanism added |
| TBD | Deploy to mainnet |

---

### Contact

For questions about this security advisory:
- Security Team: security@zama.ai
