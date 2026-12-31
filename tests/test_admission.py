import unittest
from linux.admission import choose

CONFIG = dict(budget=42, reserve=16, emergency=3.5)
HOST = dict(idle=65, free=50, disk=100, swapOut=0, memoryPSI=0, ioPSI=0)


def job(ram=24, cpu=6, priority=3, at=0, resident=0):
    return locals()


class Admission(unittest.TestCase):
    def test_simultaneous_heavy_jobs_do_not_double_spend(self):
        a, b = job(), job(22)
        self.assertEqual(choose(CONFIG, HOST, [], [a, b], 1), [a])
        self.assertEqual(choose(CONFIG, HOST, [a], [b], 1), [])

    def test_resident_memory_counts_once_and_growth_is_reserved(self):
        host = dict(HOST, free=25)
        self.assertFalse(choose(CONFIG, host, [job()], [job(10)], 1))
        self.assertTrue(choose(CONFIG, host, [job(resident=21)], [job(10)], 1))
        self.assertFalse(choose(CONFIG, host, [job(resident=32)], [job(10)], 1))

    def test_small_job_can_share_a_heavy_slot_but_actual_growth_is_charged(self):
        normal = dict(job(8, 4, 1), jobRam={"metadata": 2}, job="compile")
        small = dict(normal, job="metadata")
        active = [job(24), job(12)]
        self.assertEqual(choose(CONFIG, HOST, active, [normal, small], 1), [small])
        self.assertEqual(choose(CONFIG, HOST, active + [small], [small], 1), [small])
        self.assertFalse(choose(CONFIG, HOST, active + [dict(small, resident=5)], [small], 1))
        self.assertEqual(choose(CONFIG, dict(HOST, free=6), [], [small, small], 1), [small])

    def test_busy_host_keeps_space_for_sync_and_planning(self):
        host = dict(HOST, idle=25)
        batch = job(6, 4)
        active = [job(16, 8), job(12, 8), batch]
        self.assertFalse(choose(CONFIG, host, active, [batch], 1))
        sync = dict(job(6, 4, 1), job="sync", jobCpu={"sync": 3})
        plan = dict(job(2, 2, 1), job="plan", jobCpu={"plan": 1})
        self.assertEqual(choose(CONFIG, host, active, [sync, plan], 1), [sync, plan])
        self.assertEqual(choose(CONFIG, host, active + [sync], [plan, plan], 2), [plan])
        self.assertFalse(choose(CONFIG, host, active, [dict(sync, ram=9)], 2))

    def test_deploy_gets_headroom_and_bypasses_soft_pressure(self):
        release = job(6, 4, 1)
        for field in ("swapOut", "ioPSI"):
            self.assertEqual(choose(CONFIG, dict(HOST, **{field: 2000}), [], [job(), release], 1), [release])
        self.assertFalse(choose(CONFIG, dict(HOST, free=8), [], [release], 1))
        self.assertFalse(choose(CONFIG, dict(HOST, disk=2), [], [release], 1))
        self.assertFalse(choose(CONFIG, dict(HOST, memoryPSI=8), [], [release], 1))

    def test_cpu_bursts_only_on_idle_host(self):
        active = [job(6, 8), job(6, 8), job(6, 4)]
        self.assertTrue(choose(CONFIG, dict(HOST, idle=52), active, [job(4, 4)], 1))
        self.assertFalse(choose(CONFIG, dict(HOST, idle=52, memoryPSI=2), active, [job(4, 4)], 90))
        self.assertFalse(choose(CONFIG, dict(HOST, idle=30), active, [job(4, 4)], 1))

    def test_old_batch_waiter_yields_to_new_deployment(self):
        jobs = [job(22, 6, 4), job(6, 4, 1, 400), job(12, 2, 3, 400)]
        self.assertEqual(choose(CONFIG, HOST, [job(18)], jobs, 401), [jobs[1]])

    def test_waiting_build_allows_deploys_that_fit_after_current_jobs_finish(self):
        build = job(24, 8, 0)
        deploy = job(6, 4, 1, 390)
        batch = job(9, 4, 3, 400)
        active = [job(12, resident=8), job(9, 4, resident=8)]
        host = dict(HOST, free=31)
        self.assertEqual(choose(CONFIG, host, active, [build, deploy, deploy, batch], 401), [deploy, deploy])
        # Across polls, backfilled jobs must still count against the reserved capacity.
        later = dict(deploy, grantedAt=401, resident=5)
        self.assertFalse(choose(CONFIG, HOST, [active[0], later, later], [build, batch], 402))
        self.assertEqual(choose(CONFIG, HOST, [later, later], [build, batch], 403), [build])

    def test_late_start_of_older_build_does_not_block_safe_backfill(self):
        config = dict(budget=66, reserve=22, emergency=5)
        host = dict(HOST, free=47)
        running = dict(job(22, 3, at=0, resident=7), grantedAt=900)
        waiting = job(22, 3, at=500)
        unit = job(9, 4, at=700)
        # Two builds cannot fit now. A unit fits both now and after the
        # older build finishes, even though it started after the grace period.
        self.assertEqual(choose(config, host, [running], [waiting, unit], 1600), [unit])
        # A later arrival granted at the same time must still count.
        newer = dict(running, at=600)
        self.assertFalse(choose(config, host, [newer], [waiting, unit], 1600))

    def test_older_batch_backfill_still_counts_against_release_headroom(self):
        active = dict(job(20), grantedAt=0)
        release = job(24, 4, 0, at=500)
        batch = job(10, 4, 3, at=100)
        deploy = job(10, 4, 1, at=802)
        self.assertEqual(choose(CONFIG, HOST, [active], [release, batch], 801), [batch])
        running = dict(batch, grantedAt=801)
        self.assertFalse(choose(CONFIG, HOST, [active, running], [release, deploy], 802))
        self.assertEqual(choose(CONFIG, HOST, [running], [release, deploy], 803), [release])

    def test_backfill_keeps_cpu_and_available_memory_for_the_waiter(self):
        build = job(24, 8, 0)
        small = job(5, 4, 1, 390)
        active = [job(20, 6, resident=18)]
        self.assertFalse(choose(CONFIG, dict(HOST, free=13), active, [build, small], 401))
        recent = [dict(job(3, 8), grantedAt=350), dict(job(3, 6), grantedAt=360)]
        self.assertFalse(choose(CONFIG, dict(HOST, idle=30), active + recent, [build, small], 401))

    def test_oversized_waiter_cannot_block_an_idle_host_forever(self):
        self.assertEqual(choose(CONFIG, dict(HOST, free=22), [], [job(24), job(4)], 600), [job(4)])
