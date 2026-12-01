"""The player browse experience: visibility, the search/status filters,
the pool pages, and the pool progress rows (content/views.py)."""
import datetime

from django.test import TestCase
from django.utils import timezone
from django.urls import reverse

from portal.apps.content.models import AcceptedAnswer, Challenge, Pool, Question
from portal.apps.submissions.models import DataRevision, Solve, Submission
from portal.apps.testutils import make_user


def add_question(challenge, answers, points=100):
    question = Question.objects.create(challenge=challenge, prompt="Prompt", points=points)
    for answer in answers:
        AcceptedAnswer.objects.create(question=question, value=answer)
    return question


class BrowseTestBase(TestCase):
    def setUp(self):
        self.user = make_user("960000000000000001", "Browser")
        self.client.force_login(self.user)
        self.pool = Pool.objects.create(name="Warmups", slug="warmups", order=0)
        self.solved = Challenge.objects.create(
            title="Alpha", slug="alpha", lifecycle=Challenge.Lifecycle.PUBLISHED,
            description="first challenge")
        self.solved.memberships.create(pool=self.pool)
        self.question = add_question(self.solved, ["flag{a}"], points=100)
        self.unsolved = Challenge.objects.create(
            title="Beta", slug="beta", lifecycle=Challenge.Lifecycle.PUBLISHED,
            description="second challenge")
        self.unsolved.memberships.create(pool=self.pool)
        add_question(self.unsolved, ["flag{b}"], points=200)

    def solve(self, question):
        submission = Submission.objects.create(
            user=self.user, question=question, raw="flag{a}",
            answer="flag{a}", correct=True, generation=DataRevision.current())
        Solve.objects.create(user=self.user, question=question,
                             submission=submission, solved_at=submission.submitted_at)


class HomeVisibilityTests(BrowseTestBase):
    def test_published_shown_draft_and_archived_hidden(self):
        Challenge.objects.create(title="Secret", slug="secret",
                                 lifecycle=Challenge.Lifecycle.DRAFT)
        Challenge.objects.create(title="Old", slug="old",
                                 lifecycle=Challenge.Lifecycle.ARCHIVED)
        rows = [r["challenge"].slug for r in self.client.get(reverse("home")).context["rows"]]
        self.assertIn("alpha", rows)
        self.assertIn("beta", rows)
        self.assertNotIn("secret", rows)
        self.assertNotIn("old", rows)

    def test_future_go_live_hidden_until_it_passes(self):
        self.solved.go_live = timezone.now() + datetime.timedelta(hours=1)
        self.solved.save()
        rows = [r["challenge"].slug for r in self.client.get(reverse("home")).context["rows"]]
        self.assertNotIn("alpha", rows)
        self.solved.go_live = timezone.now() - datetime.timedelta(hours=1)
        self.solved.save()
        rows = [r["challenge"].slug for r in self.client.get(reverse("home")).context["rows"]]
        self.assertIn("alpha", rows)


class HomeFilterTests(BrowseTestBase):
    def test_status_filter_solved_and_unsolved(self):
        self.solve(self.question)
        solved_rows = [
            r["challenge"].slug
            for r in self.client.get(reverse("home"), {"status": "solved"}).context["rows"]]
        self.assertEqual(solved_rows, ["alpha"])
        unsolved_rows = [
            r["challenge"].slug
            for r in self.client.get(reverse("home"), {"status": "unsolved"}).context["rows"]]
        self.assertEqual(unsolved_rows, ["beta"])

    def test_search_matches_title_and_description(self):
        rows = [r["challenge"].slug
                for r in self.client.get(reverse("home"), {"q": "second"}).context["rows"]]
        self.assertEqual(rows, ["beta"])
        rows = [r["challenge"].slug
                for r in self.client.get(reverse("home"), {"q": "ALPHA"}).context["rows"]]
        self.assertEqual(rows, ["alpha"])  # case-insensitive
        rows = [r["challenge"].slug
                for r in self.client.get(reverse("home"), {"q": "no-such-word"}).context["rows"]]
        self.assertEqual(rows, [])

    def test_pool_page_shows_only_that_pools_challenges(self):
        other = Challenge.objects.create(title="Elsewhere", slug="elsewhere",
                                         lifecycle=Challenge.Lifecycle.PUBLISHED)
        pool2 = Pool.objects.create(name="Main", slug="main", order=1)
        other.memberships.create(pool=pool2)
        rows = [r["challenge"].slug
                for r in self.client.get(reverse("pool", args=["warmups"])).context["rows"]]
        self.assertEqual(sorted(rows), ["alpha", "beta"])


class PoolPageProgressTests(BrowseTestBase):
    def test_pool_page_counts_totals_and_solves(self):
        self.solve(self.question)
        response = self.client.get(reverse("pools"))
        pool_rows = response.context["rows"]
        self.assertEqual(len(pool_rows), 1)
        self.assertEqual(pool_rows[0]["total"], 2)
        self.assertEqual(pool_rows[0]["solved"], 1)

    def test_pool_page_skips_invisible_challenges_in_counts(self):
        self.solved.lifecycle = Challenge.Lifecycle.ARCHIVED
        self.solved.save()
        self.solve(self.question)
        response = self.client.get(reverse("pools"))
        pool_rows = response.context["rows"]
        self.assertEqual(pool_rows[0]["total"], 1)   # only beta remains visible
        self.assertEqual(pool_rows[0]["solved"], 0)  # the solve was on alpha


class AnonymousVisibilityTests(TestCase):
    def test_anonymous_is_bounced_to_login(self):
        """The browse experience requires login; nothing leaks unauthenticated."""
        response = self.client.get(reverse("home"))
        self.assertEqual(response.status_code, 302)
        self.assertIn("login", response.url)
