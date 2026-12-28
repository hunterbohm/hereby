from decimal import Decimal

import pytest

from lml_numbers import annotate, differing_pairs, numbers, possible_shorthand


@pytest.mark.parametrize('text,expected', [
    ('Retainer discount is fifteen percent for a twelve month commitment.', [(15, 'percent'), (12, 'number')]),
    ('Sam agreed to a three week cutover', [(3, 'number')]),
    ('twenty-five thousand dollars', [(25000, 'USD')]),
    ('one more thing, one percent', [(1, 'percent')]),
])
def test_spelled_out_numbers(text, expected):
    assert [(n.value, n.unit) for n in numbers(text)] == [(Decimal(v), u) for v, u in expected]


@pytest.mark.parametrize('spoken,written', [
    ('one hundred and five dollars', '$105'),
    ('A hundred and five dollars', '$105'),
    ('one hundred five dollars', '$105'),
    ('a hundred and one dollars', '$101'),
    ('twelve hundred and fifty dollars', '$1,250'),
    ('two hundred and seventy-five thousand dollars', '$275,000'),
    ('one hundred and twenty percent', '120%'),
])
def test_hundreds_and_the_rest_are_one_number(spoken, written):
    [said], record = numbers(f'It costs {spoken} in total'), numbers(f'It costs {written} in total')
    assert said.raw == spoken and said.unit == record[0].unit and differing_pairs([said], record) == []


@pytest.mark.parametrize('text,expected', [
    ('one hundred and two hundred dollars', [100, 200]),
    ('one hundred and twenty five hundred dollars', [100, 2500]),
    ('one hundred and two hundred and five dollars', [100, 205]),
    ('between one hundred and five thousand dollars', [100, 5000]),
    ('Between about eight hundred and two thousand dollars', [800, 2000]),
    ('they paid both one hundred and five thousand dollars', [100, 5000]),
    ('between one and two, a hundred and five dollars', [2, 105]),
    ('from one hundred and ten to one hundred and twenty dollars', [110, 120]),
    ('one hundred dollars and five cents', [100, 5]),
    ('one hundred percent and five dollars', [100, 5]),
    ('one hundred, and five came later', [100, 5]),
    ('fifty and sixty dollars', [50, 60]),
    ('two hundred and then five dollars', [200, 5]),
    ('a hundred reasons and five dollars', [5]),
])
def test_and_between_two_numbers_leaves_two(text, expected):
    assert [n.value for n in numbers(text)] == expected


def test_single_digits_are_not_shorthand_for_longer_numbers():
    three, two_thirty = numbers('3 weeks')[0], numbers('230 people')[0]
    assert not possible_shorthand(three, two_thirty)
    assert not possible_shorthand(numbers('December 1st')[0], numbers('twelve months')[0])
    assert possible_shorthand(numbers('425 for phase one')[0], numbers('$42,500 for phase one')[0])


def test_answer_annotation_has_no_single_digit_noise():
    text = "I'll double check, but my notes say 6 weeks, starting December 1st."
    assert 'shorthand' not in annotate(text, [('Retainer is fifteen percent for twelve months.', 'brief')])
